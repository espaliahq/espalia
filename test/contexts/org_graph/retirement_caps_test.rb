# frozen_string_literal: true

require "test_helper"

class OrgGraph::RetirementCapsTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze
  PERIOD_COLUMNS = %w[subject_id key value provider effective_from effective_to event_id learned_by_event_id superseded_by_event_id].freeze

  setup do
    @tenant = create(:tenant)
    @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @team_level = SecureRandom.uuid_v7
    @payments, @billing = Array.new(2) { SecureRandom.uuid_v7 }

    as_tenant do
      @ada, @grace = create_list(:person, 2, tenant: @tenant)
      @structure.define_taxonomy([ { level_id: @team_level, name: "Team" } ], effective_on: "2026-01-01")
      @structure.create_unit(@payments, "Payments", level_id: @team_level, effective_on: "2026-01-01")
      @structure.create_unit(@billing, "Billing", level_id: @team_level, effective_on: "2026-01-01")
      [ @ada, @grace ].each { |person| @people.record_person(person.id, **ESPALIA, employment_status: "employed") }
      @people.set_membership(@ada.id, @payments, allocation: 0.6, **ESPALIA)
      @people.set_membership(@ada.id, @billing, allocation: 0.4, **ESPALIA)
      @people.set_membership(@grace.id, @billing, **ESPALIA)
      @admin = admin
    end
  end

  should "say a retirement changed back whole was changed back, though an end it capped stays (#784)" do
    as_tenant do
      @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
      @structure.retire_unit(@billing, effective_on: "2026-07-10")
      @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05")
    end
    cause = retirement_cause
    assert_includes as_tenant { OrgUnitActivity.caused_by(cause).map(&:event_type) }, "MembershipEndMoved"
    assert_equal 1, change_back_retirement

    assert_equal "This change has already been changed back", as_tenant { handler.group_refusal(cause) }
  end

  context "a leaving corrected past a retirement" do
    setup do
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-06-30")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
      end
    end

    should "cap the end at the retirement, naming it and the date the leaving asked for" do
      cap = ada_moves.last

      assert_equal [ @billing, "2026-07-10" ], cap.data.values_at(:unit_id, :effective_on)
      assert_equal [ retirement.event_id, "2026-07-15" ], cap.data.values_at(:capped_by_id, :uncapped_on)
    end

    should "lift the end to the corrected leaving date once the retirement is changed back" do
      change_back_retirement

      assert as_tenant { OrgUnit.find(@billing).retired_on.nil? }
      assert_equal "2026-07-15", billing_end
    end

    should "lift to the newest leaving date after a second correction while the unit is retired" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-20") }
      change_back_retirement

      assert_equal "2026-07-20", billing_end
    end

    should "lift no further than a leaving corrected back below the uncapped date" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-12") }
      change_back_retirement

      assert_equal "2026-07-12", billing_end
    end
    should "rewrite the cap with a second correction, offering no change back of its own" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-20") }
      rewrite = ada_moves.last

      assert_equal [ "2026-07-10", "2026-07-10", "2026-07-20" ], rewrite.data.values_at(:effective_on, :was_on, :uncapped_on)
      row = as_tenant { OrgUnitActivity.find_by!(event_id: rewrite.event_id) }
      assert_not row.reversible?
      assert_not_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin).refusal(row) }
    end

    should "leave an end moved since the cap where it is, and still change the retirement back" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05") }
      change_back_retirement

      assert as_tenant { OrgUnit.find(@billing).retired_on.nil? }
      assert_equal "2026-07-05", billing_end
    end

    should "count no end kept, before and after, when every end lifts" do
      assert_equal 0, as_tenant { handler.ends_kept(retirement_cause) }
      assert_equal 0, change_back_retirement
      assert_not reinstated.data.key?(:ends_kept)
      assert_equal({ "reinstated" => true }, reinstated_row.after)
    end

    should "count an end kept the same before and after, on the event and the unit's activity" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05") }
      previewed = as_tenant { handler.ends_kept(retirement_cause) }

      assert_equal 1, previewed
      assert_equal previewed, change_back_retirement
      assert_equal 1, reinstated.data[:ends_kept]
      assert_equal({ "reinstated" => true, "ends_kept" => 1 }, reinstated_row.after)
      parts = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@billing), actor: @admin).items.flat_map(&:parts) }
      description = parts.find { it.entry.event_type == "UnitReinstated" }.description
      assert_equal "Brought the unit back, leaving 1 last day where it was", description
    end

    should "count no end kept, and report, when a capped person can't be read" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05") }
      repository = OrgGraph::Repository.new

      repository.stub(:load_person, ->(*) { raise KeyError, "an unreadable stream" }) do
        assert_error_reported(KeyError) do
          assert_equal 0, as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin, repository:).ends_kept(retirement_cause) }
        end
      end
    end

    should "count no end kept while the activity is rebuilt" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05") }
      cause_id = retirement_cause

      ProjectionVersion.stub(:unless_rebuilding, ->(*, **) { raise ProjectionVersion::Rebuilding }) do
        assert_equal 0, as_tenant { handler.ends_kept(cause_id) }
      end
    end

    should "carry the count into no later row" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05") }
      change_back_retirement
      as_tenant do
        @people.set_membership(@grace.id, @billing, allocation: 0.5, provider: "espalia", effective_on: "2026-07-20")
        @structure.rename_unit(@billing, "Invoicing", effective_on: "2026-07-21")
        @structure.retire_unit(@billing, effective_on: "2026-08-01")
      end

      rows = as_tenant { OrgUnitActivity.where(unit_id: @billing).where("position > ?", reinstated_row.position).to_a }
      assert_operator rows.size, :>=, 3
      rows.each { assert_not_includes it.before.to_h.keys, "ends_kept", it.event_type }
      rows.each { assert_not_includes it.after.to_h.keys, "ends_kept", it.event_type }
    end

    should "read the same after a replay, and change back the same" do
      before = membership_state
      previewed = as_tenant { handler.ends_kept(retirement_cause) }
      as_tenant do
        [ OrgGraph::Projections::History, OrgGraph::Projections::Members ].each do |projection_class|
          Projections::Replayer.replay(projection_class:, tenant: @tenant)
        end
      end

      assert_equal before, membership_state
      assert_equal previewed, as_tenant { handler.ends_kept(retirement_cause) }
      change_back_retirement
      assert_equal "2026-07-15", billing_end
    end

    should "refuse to change back the change back, by name, leaving the lifted end" do
      change_back_retirement
      cause_id = reinstated_row.cause_id

      assert_equal "Bringing Billing back can't be changed back", as_tenant { handler.group_refusal(cause_id) }
      assert_raises(RuntimeError, match: /Bringing Billing back can't be changed back/) do
        as_tenant { handler.change_back_group(cause_id) }
      end
      assert_equal "2026-07-15", billing_end
    end
  end

  context "a retirement whose only memberships are ends it capped" do
    setup do
      as_tenant do
        @people.end_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-06-30")
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-06-30")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
      end
    end

    # No one has that split today: the right to bring a unit back covers its memberships, so the policy is stubbed.
    should "refuse the change back in the preview and the write alike if bringing a unit back ever outreaches its memberships" do
      written = structure_events.to_a.size
      refusal, raised = without_membership_rights do
        as_tenant { [ handler.group_refusal(retirement_cause), assert_raises(OrgGraph::Authorization::Refused) { change_back_retirement } ] }
      end

      assert_match(/can change this membership/, refusal)
      assert_equal refusal, raised.message
      assert_equal written, structure_events.to_a.size
      assert as_tenant { OrgUnit.find(@billing).retired_on }
    end
  end

  context "a membership ending after a retirement backdated before it" do
    setup do
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "cap the end at the retirement, caused by it" do
      cap = ada_moves.sole

      assert_equal [ @billing, "2026-07-10", "2026-07-15" ], cap.data.values_at(:unit_id, :effective_on, :was_on)
      assert_equal [ retirement.event_id, "2026-07-15" ], cap.data.values_at(:capped_by_id, :uncapped_on)
      assert_equal retirement.event_id, cap.metadata[:causation_id]
    end

    should "end a membership still open at the retirement without a cap" do
      ended = person_events(@grace).grep(OrgGraph::Events::MembershipEnded).sole

      assert_equal [ @billing, "2026-07-10" ], ended.data.values_at(:unit_id, :effective_on)
      assert_empty person_events(@grace).grep(OrgGraph::Events::MembershipEndMoved)
    end

    should "lift the end back once the retirement is changed back" do
      change_back_retirement

      assert_equal "2026-07-15", billing_end
    end

    should "read as changed back when the end it held back stays, saying the last day stayed" do
      cause_id = retirement_cause
      cap = ada_moves.sole
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05") }
      assert_equal 1, change_back_retirement

      assert_equal [ cap.event_id ], reinstated.data[:kept_cap_ids]
      item = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@billing), actor: @admin).items.find { it.group.cause_id == cause_id } }
      assert item.group.changed_back?
      kept = item.parts.find { it.entry.event_id == cap.event_id }
      assert kept.end_kept
      assert_equal "Moved #{@ada.name}'s last day to 10 Jul 2026, where it stayed when the unit came back", kept.description
      assert_not_nil as_tenant { handler.refusal(kept.entry) }, "a kept end offers no change back of its own"

      group = as_tenant { Operations::OrgGraph::Activity.call(context: @admin, params: { unit_id: @billing }) }[:groups]
                .find { it[:cause_id] == cause_id }
      assert group[:changed_back]
      assert_equal [ true, true ], group[:parts].find { it[:id] == kept.entry.id }.values_at(:changed_back, :end_kept)
    end

    should "change back with a forgotten person's held-back end kept, naming no one in the count" do
      cause_id = retirement_cause
      cap = ada_moves.sole
      name = @ada.name
      as_tenant { @people.forget_person(@ada.id, effective_on: "2033-11-01", reason: "retention", retention_years: 7) }
      forgotten = person_events(@ada).map(&:event_id)

      assert_nil as_tenant { handler.group_refusal(cause_id) }
      assert_equal 1, as_tenant { handler.ends_kept(cause_id) }
      assert_equal 1, change_back_retirement

      assert_equal forgotten, person_events(@ada).map(&:event_id)
      assert_equal [ 1, [ cap.event_id ] ], reinstated.data.values_at(:ends_kept, :kept_cap_ids)
      items = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@billing), actor: @admin).items }
      assert items.find { it.group.cause_id == cause_id }.group.changed_back?
      count = items.flat_map(&:parts).find { it.entry.event_type == "UnitReinstated" }.description
      assert_equal "Brought the unit back, leaving 1 last day where it was", count
      assert_no_match(/#{Regexp.escape(name)}|#{@ada.id}/, count)
    end

    should "read as changed back when a correction replaced its cap and the end lifts" do
      cause_id = retirement_cause
      replaced = ada_moves.sole
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-20") }
      assert_equal 0, change_back_retirement

      assert_equal "2026-07-20", billing_end
      assert_equal [ replaced.event_id ], reinstated.data[:superseded_cap_ids]
      assert_nil reinstated.data[:kept_cap_ids]
      assert_superseded_settled(cause_id, replaced)
    end

    should "read as changed back when a correction replaced its cap and the end stays" do
      cause_id = retirement_cause
      replaced = ada_moves.sole
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-20")
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05")
      end
      assert_equal 1, change_back_retirement

      assert_equal [ replaced.event_id ], reinstated.data[:superseded_cap_ids]
      assert_nil reinstated.data[:kept_cap_ids]
      assert_superseded_settled(cause_id, replaced)
    end

    should "mark nothing kept when the end it held back lifts" do
      change_back_retirement

      assert_not reinstated.data.key?(:kept_cap_ids)
      assert_equal ada_moves.last.event_id, as_tenant { OrgUnitActivity.find_by!(event_id: ada_moves.first.event_id).changed_back_by_id },
                   "the lift marks its own cap"
    end
  end

  context "two periods in the unit that end after a retirement backdated before both" do
    setup do
      as_tenant do
        @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-07-15")
        @people.set_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-08-01")
        @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-08-20")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "end each period on the retirement date or its start, each named by its own cap" do
      assert_equal [ %w[2026-07-10 2026-07-15], %w[2026-08-01 2026-08-20] ],
                   ada_moves.map { it.data.values_at(:effective_on, :was_on) }
      assert ada_moves.all? { it.data[:capped_by_id] == retirement.event_id }
      assert_equal [ [ "2026-02-01", "2026-07-11" ], [ "2026-08-01", "2026-08-02" ] ], billing_periods
    end

    should "bring both ends back once the retirement is changed back" do
      assert_equal 0, change_back_retirement

      assert_equal [ [ "2026-02-01", "2026-07-16" ], [ "2026-08-01", "2026-08-21" ] ], billing_periods
    end
  end

  context "a person who joined the unit again the day after their earlier period ended" do
    setup do
      as_tenant do
        @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-07-11")
        @people.set_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-07-12")
        @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-08-20")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "lift both ends back to their own last days, keeping none" do
      assert_equal 0, as_tenant { handler.ends_kept(retirement_cause) }
      assert_equal 0, change_back_retirement

      assert_nil reinstated.data[:kept_cap_ids]
      assert_equal [ [ "2026-02-01", "2026-07-12" ], [ "2026-07-12", "2026-08-21" ] ], billing_periods
    end
  end

  context "a person back in the unit the day after an earlier period ended, both after the retirement" do
    setup do
      as_tenant do
        @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-07-10")
        @people.set_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-07-11")
        @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-08-31")
        @structure.retire_unit(@billing, effective_on: "2026-06-30")
      end
    end

    should "return each end to its own last day, keeping none" do
      assert_equal 0, change_back_retirement

      assert_equal %w[2026-07-10 2026-08-31], lifts(@ada).map { it.data[:effective_on] }.sort
      assert_nil reinstated.data[:kept_cap_ids]
    end

    should "show History both periods in full once the retirement is changed back" do
      change_back_retirement

      assert_equal [ [ "2026-02-01", "2026-07-11" ], [ "2026-07-11", "2026-09-01" ] ], billing_periods
    end

    should "return each end to its own last day when the lifts name no period, as end moves written before that" do
      unnamed_lifts { change_back_retirement }

      assert(lifts(@ada).none? { it.data.key?(:period_entered_by) })
      assert_equal %w[2026-07-10 2026-08-31], ada_periods.map { it[:last] }
      assert_equal [ [ "2026-02-01", "2026-07-11" ], [ "2026-07-11", "2026-09-01" ] ], billing_periods
    end
  end

  should "count the ends two people keep, and say so" do
    as_tenant do
      [ @ada, @grace ].each { @people.leave(it.id, provider: "espalia", effective_on: "2026-07-15") }
      @structure.retire_unit(@billing, effective_on: "2026-07-10")
      [ @ada, @grace ].each { @people.leave(it.id, provider: "espalia", effective_on: "2026-07-05") }
    end

    assert_equal 2, as_tenant { handler.ends_kept(retirement_cause) }
    assert_includes sidebar_text, "2 last days will stay where they are."
    assert_equal 2, change_back_retirement
    parts = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@billing), actor: @admin).items.flat_map(&:parts) }
    assert_equal "Brought the unit back, leaving 2 last days where they were",
                 parts.find { it.entry.event_type == "UnitReinstated" }.description
  end

  should "cap only the periods that end after the retirement" do
    as_tenant do
      @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-03-31")
      @people.set_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-06-01")
      @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-07-15")
      @structure.retire_unit(@billing, effective_on: "2026-07-10")
    end

    assert_equal [ %w[2026-07-10 2026-07-15] ], ada_moves.map { it.data.values_at(:effective_on, :was_on) }
    assert_equal [ [ "2026-02-01", "2026-04-01" ], [ "2026-06-01", "2026-07-11" ] ], billing_periods
  end

  should "count an end kept on every unit a retirement's cause changed, not only the retired one" do
    cause_id = "rename-and-retire"
    as_tenant do
      @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
      shared = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id:)
      shared.rename_unit(@payments, "Payments and Billing", effective_on: "2026-07-10")
      shared.retire_unit(@billing, effective_on: "2026-07-10")
      @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05")
    end
    item = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@payments), actor: @admin).items.find { it.group.cause_id == cause_id } }

    assert_nil item.refusal
    assert_equal 1, item.ends_kept
    assert_equal item.ends_kept, as_tenant { handler.change_back_group(cause_id) }
  end

  context "a forgotten former member whose end falls after a retirement backdated before it" do
    setup do
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
        @people.forget_person(@ada.id, effective_on: "2033-11-01", reason: "retention", retention_years: 7)
        @forgotten = person_events(@ada).map(&:event_id)
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "retire the unit, writing nothing to the forgotten stream" do
      assert_equal Date.new(2026, 7, 10), as_tenant { OrgUnit.find(@billing).retired_on }
      assert_equal @forgotten, person_events(@ada).map(&:event_id)
    end

    should "name the forgotten person nowhere in the retirement" do
      assert_not_includes retirement.data.values.flatten.map(&:to_s), @ada.id
    end
  end

  context "a period of the unit after a move away and back, both outliving a retirement" do
    setup do
      as_tenant do
        @people.move_membership(@grace.id, @billing, @payments, effective_on: "2026-07-15")
        @people.move_membership(@grace.id, @payments, @billing, effective_on: "2026-08-01")
        @people.end_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-08-20")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "lift each period's end once the retirement is changed back" do
      change_back_retirement

      assert_equal %w[2026-07-15 2026-08-20], lifts(@grace).map { it.data[:effective_on] }
    end
  end

  context "a period moved into the unit from one joined before the unit's earlier period" do
    setup do
      as_tenant do
        @people.end_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-03-01")
        @people.set_membership(@grace.id, @payments, provider: "espalia", effective_on: "2026-03-01", allocation: 0.5)
        @people.set_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-04-01", allocation: 0.5)
        @people.end_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-07-15")
        @people.move_membership(@grace.id, @payments, @billing, effective_on: "2026-08-01")
        @people.end_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-08-20")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "bound the earlier lift by the day the person moved in, not the start the move carried" do
      change_back_retirement

      assert_equal %w[2026-07-15 2026-08-20], lifts(@grace).map { it.data[:effective_on] }
    end
  end

  context "a rejoin on the day the person's earlier period in the unit ended, with the retirement that day" do
    setup do
      as_tenant do
        @people.end_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-07-10")
        @people.set_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-07-10")
        @people.end_membership(@grace.id, @billing, provider: "espalia", effective_on: "2026-07-20")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "leave the later period ending on its own last day once the retirement is changed back" do
      change_back_retirement

      assert_equal "2026-07-20", last_end(@grace)
    end

    should "cap the later period alone, naming it" do
      later = person_events(@grace).grep(OrgGraph::Events::MembershipSet).last

      assert_equal [ [ "2026-07-10", "2026-07-20", later.event_id ] ],
                   person_events(@grace).grep(OrgGraph::Events::MembershipEndMoved).map { it.data.values_at(:effective_on, :was_on, :period_entered_by) }
    end

    should "show no one in the unit on a day after the retirement" do
      snapshot = as_tenant { OrgGraph::AsOf.new(context: @admin, date: Date.new(2026, 7, 15)).call }

      assert_not snapshot.memberships.any? { it.unit_id == @billing }
    end

    should "list no member of the unit" do
      assert_not as_tenant { OrgMembership.exists?(unit_id: @billing) }
    end

    should "show History the later period ending on the retirement day" do
      periods = as_tenant { OrgFactPeriod.current.where(subject_id: @grace.id, fact: "membership", key: @billing).where.not(value: nil) }

      assert_equal [ Date.new(2026, 7, 10), Date.new(2026, 7, 11) ], periods.order(:effective_from).last.values_at(:effective_from, :effective_to)
    end

    should "show History the later period in full once the retirement is changed back" do
      change_back_retirement
      periods = as_tenant { OrgFactPeriod.current.where(subject_id: @grace.id, fact: "membership", key: @billing).where.not(value: nil) }

      assert_equal [ Date.new(2026, 7, 10), Date.new(2026, 7, 21) ], periods.order(:effective_from).last.values_at(:effective_from, :effective_to)
    end
  end

  private

  def assert_superseded_settled(cause_id, replaced)
    item = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@billing), actor: @admin).items.find { it.group.cause_id == cause_id } }
    assert item.group.changed_back?
    part = item.parts.find { it.entry.event_id == replaced.event_id }
    assert part.entry.changed_back?
    assert_not part.end_kept, "a replaced cap doesn't say its last day stayed"
  end

  def as_tenant(&block)
    ActsAsTenant.with_tenant(@tenant, &block)
  end

  # Every other right stays, so only the capped memberships refuse.
  def without_membership_rights(&)
    build = OrgGraphPolicy.method(:new)
    refusing = lambda do |*args|
      build.call(*args).tap { |policy| policy.define_singleton_method(:edit_membership?) { |*| false } }
    end
    OrgGraphPolicy.stub(:new, refusing, &)
  end

  def admin
    tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
    AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
  end

  def retirement = structure_events.grep(OrgGraph::Events::UnitRetired).last

  def retirement_cause = as_tenant { OrgUnitActivity.find_by!(event_id: retirement.event_id, unit_id: @billing).cause_id }

  def change_back_retirement = as_tenant { handler.change_back_group(retirement_cause) }

  def handler = OrgGraph::ChangeBackHandler.new(actor: @admin)

  def reinstated = structure_events.grep(OrgGraph::Events::UnitReinstated).last

  def reinstated_row = as_tenant { OrgUnitActivity.find_by!(event_id: reinstated.event_id) }

  def ada_moves = person_events(@ada).grep(OrgGraph::Events::MembershipEndMoved)

  def lifts(person) = person_events(person).grep(OrgGraph::Events::MembershipEndMoved).select { it.data[:changed_back_id] }

  def last_end(person)
    person_events(person).select { it.data[:unit_id] == @billing }
                         .select { [ OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipEndMoved ].include?(it.class) }
                         .last&.data&.dig(:effective_on)
  end

  def billing_end
    person_events(@ada).select { it.data[:unit_id] == @billing }
                       .select { [ OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipEndMoved ].include?(it.class) }
                       .last&.data&.dig(:effective_on)
  end

  def sidebar_text
    as_tenant do
      feed = OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@billing), actor: @admin)
      controller = ApplicationController.new
      controller.request = ActionDispatch::TestRequest.create
      Nokogiri::HTML5(controller.view_context.render(Views::Tenant::OrgGraph::ActivitySidebar.new(feed:, organisation: true))).text
    end
  end

  def billing_periods
    as_tenant do
      OrgFactPeriod.current.where(subject_id: @ada.id, fact: "membership", key: @billing).where.not(value: nil)
                   .order(:effective_from).map { [ it.effective_from.iso8601, it.effective_to&.iso8601 ] }
    end
  end

  def membership_state
    as_tenant do
      [ OrgFactPeriod.where(subject_id: [ @ada.id, @grace.id ], fact: "membership")
                     .map { it.attributes.values_at(*PERIOD_COLUMNS).map(&:to_s) }.sort,
        OrgMembership.order(:person_id, :unit_id).map { it.attributes.except("id", "created_at", "updated_at").transform_values(&:to_s) } ]
    end
  end

  def unnamed_lifts(&)
    original = OrgGraph::Events::MembershipEndMoved.method(:new)
    unnamed = ->(data:, **rest) { original.call(data: data[:changed_back_id] ? data.except(:period_entered_by) : data, **rest) }
    OrgGraph::Events::MembershipEndMoved.stub(:new, unnamed, &)
  end

  def ada_periods
    as_tenant do
      OrgGraph::PersonAggregate.new.tap { |person| person_events(@ada).each { person.apply(it) } }
                               .instance_variable_get(:@periods).fetch(@billing)
    end
  end

  def person_events(person)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant: @tenant)).to_a
  end

  def structure_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant)).to_a
  end
end
