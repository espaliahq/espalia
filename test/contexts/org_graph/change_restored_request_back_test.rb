# frozen_string_literal: true

require "test_helper"

# A request with a member part and an owner part, each changed back alone and restored on its own day or a
# later one, changes back as if it had never been made, and the unit it created retires
# ([#1026](https://github.com/espaliahq/espalia/issues/1026)). So does one with a move or a type change
# ([#1019](https://github.com/espaliahq/espalia/issues/1019)), as History, the structure aggregate and the
# projection's rows each read it.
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

  STRUCTURE_PARTS = {
    "move" => ->(structure) { structure.move_unit(@checkout, @core, effective_on: "2026-02-01") },
    "type change" => ->(structure) { structure.change_unit_kind(@checkout, @crew, effective_on: "2026-02-01") }
  }.freeze

  RESTORED_ON = { "its own day" => nil, "a later day" => "2026-02-10" }.freeze

  setup do
    @tenant = create(:tenant)
    travel_to Time.zone.parse("2026-02-20 09:00")
    @tribe, @squad = Array.new(2) { SecureRandom.uuid_v7 }
    @payments, @basket, @checkout, @core, @crew = Array.new(5) { SecureRandom.uuid_v7 }
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
      people = OrgGraph::CommandHandler.new(actor: SYSTEM)
      structure.add_level(@tribe, "Tribe", effective_on: "2026-01-01")
      structure.add_level(@squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: "2026-01-01")
      structure.create_unit(@payments, "Payments", level_id: @tribe, effective_on: "2026-01-01")
      structure.add_level(@crew, "Crew", parent_ids: [ @tribe ], top: false, effective_on: "2026-01-01")
      structure.create_unit(@core, "Core", level_id: @tribe, effective_on: "2026-01-01")
      structure.create_unit(@checkout, "Checkout", level_id: @squad, parent_id: @payments, effective_on: "2026-01-01")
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

  STRUCTURE_PARTS.each_key do |part|
    RESTORED_ON.each do |restored_when, day|
      should "change back a #{part} restored on #{restored_when}, as History, the aggregate and the rows read it" do
        before = [ dated_reads, structure_reads, places ]

        as_tenant do
          structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
          structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: "2026-02-01")
          instance_exec(structure, &STRUCTURE_PARTS[part])
        end
        restore(checkout_part, day)
        assert_not_equal before, [ dated_reads, structure_reads, places ] if day

        assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).group_refusal("request-1") }
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1") }

        assert as_tenant { OrgUnit.find(@basket).retired_on }
        assert_equal before, [ dated_reads, structure_reads, places ]
        assert_equal rows, as_tenant { rebuilt_rows }
      end
    end
  end

  should "refuse, with no day named, a move withdrawn on its own day and then restored and changed back twice" do
    before = [ dated_reads, structure_reads, places ]
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: "2026-02-01")
      instance_exec(structure, &STRUCTURE_PARTS["move"])
    end
    restore(checkout_part, "2026-02-05")
    as_tenant do
      handler = OrgGraph::ChangeBackHandler.new(actor: SYSTEM)
      %w[2026-02-07 2026-02-09].each do |day|
        latest = OrgUnitActivity.where(unit_id: @checkout, subject: "parent").order(:position).last
        handler.change_back(latest, effective_on: day)
      end
    end

    restored = [ dated_reads, structure_reads, places ]
    refused = "A change to Checkout was changed back and restored on other days, so one change back can't undo it; " \
              "change its restoration back first"
    assert_equal refused, as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).group_refusal("request-1") }
    assert_raises(RuntimeError, match: refused) { as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1") } }
    assert_equal restored, [ dated_reads, structure_reads, places ]
    assert_not_equal before, restored
  end

  STRUCTURE_PARTS.each_key do |part|
    should "change back a #{part} withdrawn on its own day and restored later, naming its own day" do
      before = [ dated_reads, structure_reads, places ]
      as_tenant do
        structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: "2026-02-01")
        instance_exec(structure, &STRUCTURE_PARTS[part])
      end
      restore(checkout_part, "2026-02-08")
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-02-01") }
      assert as_tenant { OrgUnit.find(@basket).retired_on }
      assert_equal before, [ dated_reads, structure_reads, places ]
      assert_equal rows, as_tenant { rebuilt_rows }
    end
  end

  private

  # The move, or the type change when the request made no move.
  def checkout_part
    as_tenant { OrgUnitActivity.caused_by("request-1").where(unit_id: @checkout, subject: %w[parent level]).min_by { it.subject == "parent" ? 0 : 1 } }
  end

  def structure_reads
    structure = as_tenant { OrgGraph::Repository.new.load_structure }
    DAYS.to_h { [ it, [ structure.send(:parent_on, @checkout, it.to_s), structure.send(:kind_on, @checkout, it.to_s) ] ] }
  end

  # A change back on a later day dates the unit's place from that day, as the aggregate does.
  def places = rows.map { |id, parent_id, _on, level_id| [ id, parent_id, level_id ] }

  def rows = as_tenant { OrgUnit.where(id: [ @checkout, @payments, @core ]).order(:id).pluck(:id, :parent_id, :parent_effective_on, :level_id) }

  def rebuilt_rows
    OrgGraph::Projections::Structure.reset!(tenant: @tenant)
    Projections::Replayer.replay(projection_class: OrgGraph::Projections::Structure, tenant: @tenant)
    rows
  end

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
      places = snapshot.units.reject { it.id == @basket }.to_h { [ it.id, [ it.parent_id, it.level_id ] ] }
      [ date, { memberships:, owners:, places: } ]
    end
  end
end
