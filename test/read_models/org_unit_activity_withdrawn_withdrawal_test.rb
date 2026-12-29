# frozen_string_literal: true

require "test_helper"

# Streams written before the change back handler refused the shape: a change changed back on a later day and
# restored on another, then withdrawn, and that withdrawal withdrawn. Written from raw events, as the handler
# no longer writes it.
class OrgUnitActivityWithdrawnWithdrawalTest < ActiveSupport::TestCase
  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @squads = SecureRandom.uuid_v7
    @units = Array.new(8) { SecureRandom.uuid_v7 }
    @payments = @units.first
    as_tenant do
      @lead = create(:person, tenant: @tenant)
      structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
      structure.define_taxonomy([ { level_id: @squads, name: "Squad" } ], effective_on: "2026-01-01")
      @units.each_with_index do |unit_id, index|
        structure.create_unit(unit_id, "Unit #{index}", level_id: @squads, effective_on: "2026-01-01")
        structure.add_unit_owner(unit_id, @lead.id, effective_on: "2026-01-01")
      end
      people = OrgGraph::CommandHandler.new(actor: SYSTEM)
      people.record_person(@lead.id, provider: "espalia", effective_on: "2026-01-01", employment_status: "employed")
      people.set_membership(@lead.id, @payments, provider: "espalia", effective_on: "2026-01-01")
    end
  end

  should "read an owner removal's days in force as History holds them once its withdrawal is withdrawn" do
    removal = withdrawn_withdrawal_of { |kind, on, back = nil| owner(@payments, kind, on, back) }

    assert_in_force_as_history(removal, fact: "owner", subject_id: @payments)
  end

  should "read a membership ending's days in force as History holds them once its withdrawal is withdrawn" do
    ending = withdrawn_withdrawal_of { |kind, on, back = nil| membership(kind, on, back) }

    assert_in_force_as_history(ending, fact: "membership", subject_id: @lead.id)
  end

  should "step every change of a chain whose withdrawals are never withdrawn, as folding them out would" do
    chains = [
      [ [ :added, "2026-02-15", 0 ] ],
      [ [ :added, "2026-02-15", 0 ], [ :removed, "2026-03-01", 1 ] ],
      [ [ :added, "2026-02-15", 0 ], [ :removed, "2026-03-01", 1 ], [ :added, "2026-03-01", 2 ] ],
      [ [ :added, "2026-02-15", 0 ], [ :removed, "2026-02-15", 1 ] ],
      [ [ :added, "2026-02-01", 0 ] ],
      [ [ :added, "2026-02-15", 0 ], [ :removed, "2026-03-01", 1 ], [ :added, "2026-03-10", 2 ] ],
      [ [ :added, "2026-02-15", 0 ], [ :removed, "2026-03-01", 1 ], [ :added, "2026-02-01", 0 ] ]
    ]

    chains.zip(@units.drop(1)).each do |steps, unit_id|
      ids = [ owner(unit_id, :removed, "2026-02-01") ]
      steps.each { |kind, on, back| ids << owner(unit_id, kind, on, ids[back]) }
      stepped, withdrawn, taken = as_tenant do
        entry = OrgUnitActivity.find_by!(event_id: ids.first)
        all = [ [ entry, true ], *entry.send(:traced_steps) ].sort_by { it.first.position }
        log = all.map { |(step)| [ step.event_id, step.effective_on.to_s, step.changes_back_id ] }
        refolded = OrgUnitActivity.find_by!(event_id: ids.first)
        out = OrgGraph::Withdrawal.withdrawn(log)
        [ entry.send(:in_force_days), refolded.stub(:standing_steps, all.reject { |(step)| out.include?(step.event_id) }) { refolded.send(:in_force_days) },
          OrgGraph::Withdrawal.withdrawn_withdrawals(log) ]
      end

      assert_empty taken, steps.inspect
      assert_equal stepped, withdrawn, steps.inspect
    end
  end

  private

  # A change on 1 Feb changed back on 15 Feb and restored on 1 Mar, then withdrawn on its own day, and that
  # withdrawal withdrawn on the same day.
  def withdrawn_withdrawal_of
    change = yield(:removed, "2026-02-01")
    back = yield(:added, "2026-02-15", change)
    yield(:removed, "2026-03-01", back)
    withdrawal = yield(:added, "2026-02-01", change)
    yield(:removed, "2026-02-01", withdrawal)
    change
  end

  # History starts each stretch of the change's value the day after its step, as a removal or an ending takes
  # effect the next day; the handler reads those days back as the steps' own.
  def assert_in_force_as_history(event_id, fact:, subject_id:)
    periods = as_tenant { OrgFactPeriod.current.where(subject_id:, fact:).order(:effective_from).pluck(:effective_from, :value) }
    starts = periods.each_cons(2).filter_map { |(_, was), (from, now)| from - 1 if !was.nil? && now.nil? }
    handler = OrgGraph::ChangeBackHandler.new(actor: SYSTEM)

    as_tenant do
      entry = OrgUnitActivity.find_by!(event_id:)

      assert_equal [ Date.new(2026, 2, 1), Date.new(2026, 3, 1) ], starts
      assert entry.redone?
      assert_equal starts.first, entry.in_force_from
      assert_equal starts.last, entry.in_force_again_from
      assert entry.out_of_force_again?
      assert handler.send(:out_of_force_for?, entry, nil)
      assert_not handler.send(:out_of_force_for?, entry, "2026-03-01")
      assert_equal starts.first, handler.send(:inverse_on, entry, apart_from: "cause")
      assert_not handler.send(:redone_earlier?, entry)
      assert_not handler.send(:redone_later_beside?, entry, [ entry ])
    end
  end

  def owner(unit_id, kind, on, changed_back_id = nil)
    type = kind == :added ? OrgGraph::Events::UnitOwnerAdded : OrgGraph::Events::UnitOwnerRemoved
    publish(type, :org_structure_stream, unit_id:, person_id: @lead.id, effective_on: on, changed_back_id:)
  end

  def membership(kind, on, changed_back_id = nil)
    type = kind == :added ? OrgGraph::Events::MembershipSet : OrgGraph::Events::MembershipEnded
    publish(type, [ :person_stream, @lead.id ], person_id: @lead.id, unit_id: @payments, provider: "espalia", effective_on: on, changed_back_id:)
  end

  def publish(type, stream, **data)
    event = type.new(data: data.compact, metadata: { tenant_id: @tenant.id })
    as_tenant { Rails.configuration.event_store.publish(event, stream_name: EventStreamNaming.public_send(*stream)) }
    event.event_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
