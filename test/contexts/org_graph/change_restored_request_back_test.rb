# frozen_string_literal: true

require "test_helper"

# A request with a member part and an owner part, each changed back alone and restored on its own day or a
# later one, changes back as if it had never been made, and the unit it created retires
# ([#1026](https://github.com/espaliahq/espalia/issues/1026)).
class OrgGraph::ChangeRestoredRequestBackTest < ActiveSupport::TestCase
  SYSTEM = OrgGraph::Authorization::SYSTEM
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze
  DAYS = (Date.new(2026, 1, 30)..Date.new(2026, 2, 14)).freeze

  MEMBER_PARTS = {
    "add" => ->(people) { people.set_membership(@ada.id, @basket, **ESPALIA, allocation: 1.0) },
    "end" => ->(people) { people.end_membership(@ada.id, @payments, **ESPALIA) }
  }.freeze

  OWNER_PARTS = {
    "add" => ->(structure) { structure.add_unit_owner(@basket, @lead.id, effective_on: "2026-02-01") },
    "removal" => ->(structure) { structure.remove_unit_owner(@payments, @lead.id, effective_on: "2026-02-01") }
  }.freeze

  RESTORED_ON = { "its own day" => nil, "a later day" => "2026-02-10" }.freeze

  setup do
    @tenant = create(:tenant)
    travel_to Time.zone.parse("2026-02-20 09:00")
    @tribe, @squad = Array.new(2) { SecureRandom.uuid_v7 }
    @payments, @basket = Array.new(2) { SecureRandom.uuid_v7 }
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
      people = OrgGraph::CommandHandler.new(actor: SYSTEM)
      structure.add_level(@tribe, "Tribe", effective_on: "2026-01-01")
      structure.add_level(@squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: "2026-01-01")
      structure.create_unit(@payments, "Payments", level_id: @tribe, effective_on: "2026-01-01")
      @ada, @lead = create_list(:person, 2, tenant: @tenant)
      [ @ada, @lead ].each { people.record_person(it.id, provider: "espalia", effective_on: "2026-01-01", employment_status: "employed") }
      people.set_membership(@ada.id, @payments, provider: "espalia", effective_on: "2026-01-01", allocation: 1.0)
      structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-01-01")
    end
  end

  MEMBER_PARTS.each_key do |member|
    OWNER_PARTS.each_key do |owner|
      RESTORED_ON.each do |member_when, member_day|
        RESTORED_ON.each do |owner_when, owner_day|
          should "change back a member #{member} restored on #{member_when} and an owner #{owner} restored on #{owner_when}" do
            before = dated_reads
            fold_before = fold_of(@ada)

            as_tenant do
              structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
              structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: "2026-02-01")
              instance_exec(OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1"), &MEMBER_PARTS[member])
              instance_exec(structure, &OWNER_PARTS[owner])
            end
            restore(part_for("membership:#{@ada.id}"), member_day)
            restore(part_for("owner:#{@lead.id}"), owner_day)

            assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).group_refusal("request-1") }
            as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1") }

            assert as_tenant { OrgUnit.find(@basket).retired_on }
            assert_equal fold_before, fold_of(@ada)
            assert_equal before, dated_reads
          end
        end
      end
    end
  end

  private

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def part_for(subject) = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(subject:) }

  # Changes the part back alone, then that change back, the second on `day` or the part's own day.
  def restore(part, day)
    as_tenant do
      handler = OrgGraph::ChangeBackHandler.new(actor: SYSTEM)
      handler.change_back(part)
      handler.change_back(OrgUnitActivity.find_by!(changes_back_id: part.event_id), **{ effective_on: day }.compact)
    end
  end

  def fold_of(person)
    as_tenant do
      events = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id))
                    .of_type(OrgGraph::MembershipFold::EVENTS).to_a
      OrgGraph::MembershipFold.new.tap { |fold| events.each { fold.apply(it) } }.memberships.transform_values { it.except(:entered_by) }
    end
  end

  # Ada's memberships and each unit's owners, as dated history reads them on every day around the request.
  def dated_reads
    reader = as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
    DAYS.to_h do |date|
      snapshot = as_tenant { OrgGraph::AsOf.new(context: reader, date:).call }
      memberships = snapshot.memberships.select { it.person_id == @ada.id }.map { [ it.unit_id, it.allocation.to_f ] }.sort
      owners = snapshot.units.to_h { [ it.id, it.owner_ids.sort ] }.reject { |_id, ids| ids.empty? }
      [ date, { memberships:, owners: } ]
    end
  end
end
