# frozen_string_literal: true

require "test_helper"

class OrgGraph::CreateHeldAcrossTest < ActiveSupport::TestCase
  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @admin = OrgGraph::StructureCommandHandler.new(actor: admin_context)
    @today = Date.new(2026, 11, 1)
    travel_to Time.zone.parse("2026-11-10 09:00")
    @tribe, @squad, @pod, @group, @stream = Array.new(5) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.define_taxonomy([ { level_id: @tribe, name: "Tribe" }, { level_id: @squad, name: "Squad" }, { level_id: @pod, name: "Pod" } ],
                              effective_on: @today)
    end
    @payments = create_unit("Payments", @tribe)
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: {}, effective_on: @today + 1) }
    @hub = create_unit("Hub", @group, parent_id: @payments, on: @today + 1)
    as_tenant { @admin.withdraw_structure(@payments, conversion: { @group => @squad, @stream => @pod }, effective_on: @today + 3) }
  end

  should "refuse a type change dated across a withdrawal, as the withdrawal already gave the unit a new type" do
    error = assert_raises(RuntimeError) { as_tenant { @admin.change_unit_kind(@hub, @tribe, effective_on: @today + 2) } }

    assert_equal "The unit's type last changed on #{@today + 3}, so date this then or later", error.message
  end

  should "type the unit by the rules of each day, beneath its parent" do
    fold = create_fold(withdrawn_level_id: @squad)

    assert_equal [ @group, @squad ], [ kind_on(fold, @today + 2), kind_on(fold, @today + 3) ]
    assert_equal [ @payments, @payments ], [ parent_on(fold, @today + 2), parent_on(fold, @today + 3) ]
    assert_nil structure.structure_in_force(fold)
    assert_empty structure.misplaced_units
  end

  should "write the creation, then its type on the withdrawn side, naming the creation" do
    fold = create_fold(withdrawn_level_id: @squad)

    created, retyped = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).backward.limit(2).to_a.reverse
    assert_equal [ fold, @payments, @group, (@today + 2).iso8601, @payments ],
                 created.data.values_at(:unit_id, :parent_id, :level_id, :effective_on, :structure_held_across_id)
    assert_equal [ fold, @group, @squad, (@today + 3).iso8601, created.event_id ],
                 retyped.data.values_at(:unit_id, :previous_level_id, :level_id, :effective_on, :created_id)
  end

  should "start on the withdrawn side for a creation dated while the structure stood withdrawn, and type it back when declared again" do
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group }, effective_on: @today + 5) }

    fold = create_fold(on: @today + 4, withdrawn_level_id: @squad)

    assert_equal [ @squad, @group ], [ kind_on(fold, @today + 4), kind_on(fold, @today + 5) ]
    assert_equal @payments, structure.structure_in_force(fold)
    assert_empty structure.misplaced_units
  end

  should "refuse a change to the rules above dated on a withdrawn day the creation typed, naming a day that takes it (#984)" do
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group }, effective_on: @today + 5) }
    create_fold(withdrawn_level_id: @squad)

    error = assert_raises(RuntimeError) do
      as_tenant { @system.set_kind_parents(@squad, parent_ids: [ @squad ], top: true, effective_on: @today + 4) }
    end
    assert_equal "These units sat where this structure wouldn't allow after #{@today + 4}, so date it #{@today + 5} or later: " \
                 "Hub (Squad under Tribe until #{@today + 5}), Fold (Squad under Tribe until #{@today + 5})", error.message
    as_tenant { @system.set_kind_parents(@squad, parent_ids: [ @squad ], top: true, effective_on: @today + 5) }
  end

  should "read, for a creation beneath the parent, the rules above as they stood on its first withdrawn day" do
    as_tenant do
      loaded = structure
      withdrawn = loaded.withdrawn_rules_held_beneath(@payments, @today + 2)
      assert_equal %w[Tribe Squad Pod], withdrawn.rules.kinds.map(&:name)
      assert_equal [ @tribe, @squad, @pod ], withdrawn.changeable_kind_ids
      assert_equal [ @squad, @pod ], withdrawn.fitting_kind_ids
      assert_equal [ @pod ], loaded.withdrawn_rules_held_beneath(@hub, @today + 2).fitting_kind_ids
      assert_nil loaded.withdrawn_rules_held_beneath(@payments, @today + 3)
      assert_nil loaded.withdrawn_rules_held_beneath(nil, @today + 2)
      assert_nil loaded.withdrawn_rules_held_beneath(SecureRandom.uuid_v7, @today + 2)
    end
  end

  should "refuse a type the side's rules don't hold" do
    error = assert_raises(RuntimeError) { create_fold(level_id: @squad, withdrawn_level_id: @squad) }
    assert_equal "Squad isn't a unit type of Payments's structure", error.message

    error = assert_raises(RuntimeError) { create_fold(withdrawn_level_id: @stream) }
    assert_equal "Stream isn't a unit type of the organisation's structure", error.message
  end

  should "refuse a withdrawn type that can't sit beneath the parent" do
    error = assert_raises(RuntimeError) { create_fold(withdrawn_level_id: @tribe) }

    assert_equal "These units wouldn't fit the organisation's structure on #{@today + 3}: Fold (Tribe under Tribe)", error.message
  end

  should "keep the refusal of a creation with no withdrawn type" do
    error = assert_raises(RuntimeError) { create_fold(level_id: @squad) }

    assert_equal "Payments's structure was withdrawn on #{@today + 3}, so date the change then or later", error.message
  end

  should "refuse a withdrawn type for a creation that stays in one set of rules" do
    error = assert_raises(RuntimeError) { create_fold(level_id: @squad, on: @today + 3, withdrawn_level_id: @squad) }

    assert_equal "Fold stays in one set of rules, so the creation takes no withdrawn type", error.message
  end

  should "refuse a span whose declared days had other rules, naming the day to date it from" do
    other = [ { level_id: SecureRandom.uuid_v7, name: "Guild", parent_level_ids: [], top: true } ]
    as_tenant { @admin.declare_structure(@payments, levels: other, conversion: { @squad => other.first[:level_id] }, effective_on: @today + 5) }

    error = assert_raises(RuntimeError) { create_fold(withdrawn_level_id: @squad) }
    assert_equal "Payments's structure had other rules from #{@today + 5}, so date the creation then or later", error.message
  end

  should "need the right to change the structure above, as well as the withdrawn one" do
    owner = owner_of(@payments)

    error = assert_raises(OrgGraph::Authorization::Refused) { create_fold(withdrawn_level_id: @squad, handler: owner) }
    assert_equal "You need the right to change both structures to create a unit across a withdrawal", error.message
  end

  should "show the creation and its type change as one change, and refuse to change the type change back alone" do
    fold = create_fold(withdrawn_level_id: @squad)
    entries = as_tenant { OrgUnitActivity.where(unit_id: fold).order(:position).to_a }
    retyped = entries.find { it.event_type == "UnitKindChanged" }

    assert_equal [ "UnitCreated", "UnitKindChanged" ], entries.map(&:event_type)
    assert_equal 1, entries.map(&:cause_id).uniq.size
    change_back = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    assert_equal "This came with creating Fold across a withdrawal, so it can't be changed back alone", as_tenant { change_back.refusal(retyped) }
    error = assert_raises(RuntimeError) { as_tenant { change_back.change_back(retyped) } }
    assert_equal "This came with creating Fold across a withdrawal, so it can't be changed back alone", error.message
  end

  should "keep the HRIS from creating a unit across a withdrawal, whether through the handler or the aggregate the mirror writes to" do
    hris = { provider: "hibob", external_ref: "f-1", withdrawn_level_id: @squad }
    assert_raises(OrgGraph::Authorization::Refused) { create_fold(handler: @system, **hris) }
    error = assert_raises(ArgumentError) do
      as_tenant { structure.create_unit(SecureRandom.uuid_v7, "Fold", level_id: @group, parent_id: @payments, effective_on: (@today + 2).iso8601, **hris) }
    end
    assert_equal "A mirrored unit takes no withdrawn type", error.message
  end

  should "refuse to change back a withdrawal a creation held across, naming the unit" do
    create_fold(withdrawn_level_id: @squad)
    withdrawal = as_tenant { OrgUnitActivity.where(unit_id: @payments, subject: "structure").order(:position).last.cause_id }
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    refused = "Fold was created beneath Payments's structure across this change, so it can't be changed back"

    assert_equal refused, as_tenant { handler.group_refusal(withdrawal) }
    written = event_store.read.count
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(withdrawal) } }.message
    assert_equal written, event_store.read.count
  end

  should "still refuse to change back a withdrawal a creation held across once the unit has moved out" do
    fold = create_fold(withdrawn_level_id: @squad)
    withdrawal = as_tenant { OrgUnitActivity.where(unit_id: @payments, subject: "structure").order(:position).last.cause_id }
    away = create_unit("Away", @tribe, on: @today)
    as_tenant { @admin.move_unit(fold, away, effective_on: @today + 4) }

    refused = "Fold was created beneath Payments's structure across this change, so it can't be changed back"
    assert_equal refused, as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).group_refusal(withdrawal) }
  end

  should "refuse to change back a creation held across a withdrawal, naming why" do
    fold = create_fold(withdrawn_level_id: @squad)
    cause = as_tenant { OrgUnitActivity.where(unit_id: fold).first.cause_id }
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    refused = "Fold was created across a withdrawal, which can't be changed back yet"

    assert_equal refused, as_tenant { handler.group_refusal(cause) }
    written = event_store.read.count
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(cause) } }.message
    assert_equal written, event_store.read.count
  end

  should "stamp a plan's reference on the creation and its type change, as any plan-applied creation" do
    plan_id, plan_change_id = Array.new(2) { SecureRandom.uuid_v7 }
    create_fold(withdrawn_level_id: @squad, plan_id:, plan_change_id:)

    written = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).backward.limit(2).to_a
    assert_equal [ [ plan_id, plan_change_id ] ] * 2, written.map { it.data.values_at(:plan_id, :plan_change_id) }
  end

  should "read a creation stored without a crossed structure as today: no withdrawn type, and its own change back unrefused" do
    plain = create_fold(level_id: @squad, on: @today + 4)
    created = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).backward.limit(1).to_a.sole
    cause = as_tenant { OrgUnitActivity.where(unit_id: plain).sole.cause_id }

    assert_not created.data.key?(:structure_held_across_id)
    assert_equal @squad, kind_on(plain, @today + 4)
    assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).group_refusal(cause) }
  end

  private

  def owner_of(*unit_ids)
    as_tenant do
      person = create(:person, tenant: @tenant)
      OrgGraph::CommandHandler.new(actor: SYSTEM).record_person(person.id, provider: "espalia", effective_on: @today.iso8601,
                                                                           employment_status: "employed")
      unit_ids.each { @system.add_unit_owner(it, person.id, effective_on: @today) }
      tenant_user = create(:tenant_user, tenant: @tenant, role: :member, person:)
      OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: tenant_user.user, tenant_user:, person:))
    end
  end

  def create_fold(level_id: @group, on: @today + 2, handler: @admin, **options)
    unit_id = SecureRandom.uuid_v7
    as_tenant { handler.create_unit(unit_id, "Fold", level_id:, parent_id: @payments, effective_on: on, **options) }
    unit_id
  end

  def parent_on(unit_id, day) = structure.send(:parent_on, unit_id, day.iso8601)

  def kind_on(unit_id, day) = structure.send(:kind_on, unit_id, day.iso8601)

  def event_store = Rails.configuration.event_store

  def structure = as_tenant { OrgGraph::Repository.new.load_structure }

  def groups_and_streams
    [ { level_id: @group, name: "Group", parent_level_ids: [], top: true },
      { level_id: @stream, name: "Stream", parent_level_ids: [ @group ], top: false } ]
  end

  def admin_context
    as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
  end

  def create_unit(name, level_id, parent_id: nil, on: @today)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: on) }
    unit_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
