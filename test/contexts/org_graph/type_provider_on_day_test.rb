# frozen_string_literal: true

require "test_helper"

# Region and Crew came from HiBob from 1 to 10 December and Espalia holds
# them since; Area still comes from HiBob.
class OrgGraph::TypeProviderOnDayTest < ActiveSupport::TestCase
  setup do
    travel_to Date.new(2026, 12, 31)
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
    @admin_actor = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    @admin = OrgGraph::StructureCommandHandler.new(actor: @admin_actor)
    @area, @region, @crew, @tribe, @team = Array.new(5) { SecureRandom.uuid_v7 }
    @system.add_level(@area, "Area", effective_on: "2026-12-01")
    @system.add_level(@region, "Region", effective_on: "2026-12-01")
    @system.add_level(@crew, "Crew", parent_ids: [], top: true, effective_on: "2026-12-01")
    @system.add_level(@tribe, "Tribe", parent_ids: [], top: true, effective_on: "2026-12-01")
    @system.add_level(@team, "Team", parent_ids: [ @tribe ], top: false, effective_on: "2026-12-01")
    [ [ @area, "work.area" ], [ @region, "work.region" ], [ @crew, "work.crew" ] ].each do |level_id, field|
      @system.set_level_provider(level_id, "hibob", field:, effective_on: "2026-12-01")
    end
    @system.hand_back_level(@crew, effective_on: "2026-12-10")
    @system.hand_back_level(@region, effective_on: "2026-12-10")
    @system.set_kind_parents(@crew, parent_ids: [ @tribe ], top: false, effective_on: "2026-12-10")
    @system.set_kind_parents(@region, parent_ids: [ @tribe ], top: true, effective_on: "2026-12-10")
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  context "creating a unit" do
    should "refuse a type an HRIS supplied on the day it is dated, naming the HRIS and the day" do
      error = assert_raises(RuntimeError) { create_unit("North", @region, on: "2026-12-05") }
      assert_equal "HiBob supplied this level's units on 2026-12-05", error.message
    end

    should "refuse a type an HRIS supplied on a later day the creation holds" do
      supplied_again(from: "2026-12-15", to: "2026-12-20")
      error = assert_raises(RuntimeError) { create_unit("North", @region, on: "2026-12-12") }
      assert_equal "HiBob supplied this level's units on 2026-12-15", error.message
    end

    should "accept a type Espalia held on the day it is dated" do
      assert_nothing_raised { create_unit("North", @region, on: "2026-12-10") }
    end

    should "still refuse a type an HRIS supplies today" do
      error = assert_raises(RuntimeError) { create_unit("North", @area, on: "2026-12-20") }
      assert_equal "HiBob supplies this level's units", error.message
    end
  end

  context "changing a unit's type" do
    setup do
      @commerce = create_unit("Commerce", @tribe, on: "2026-12-01")
      @payments = create_unit("Payments", @team, on: "2026-12-01", parent_id: @commerce)
    end

    should "refuse a type an HRIS supplied on the day it is dated, naming the HRIS and the day" do
      error = assert_raises(RuntimeError) { @system.change_unit_kind(@payments, @crew, effective_on: "2026-12-05") }
      assert_equal "HiBob supplied Crew units on 2026-12-05", error.message
    end

    should "accept a type Espalia held from the day it is dated" do
      assert_nothing_raised { @system.change_unit_kind(@payments, @crew, effective_on: "2026-12-12") }
    end

    should "still refuse a type an HRIS supplies today" do
      error = assert_raises(RuntimeError) { @system.change_unit_kind(@commerce, @area, effective_on: "2026-12-20") }
      assert_equal "HiBob supplies Area units", error.message
    end

    should "refuse changing a type back in its preview as its write does" do
      basket = create_unit("Basket", @region, on: "2026-12-12", parent_id: @commerce)
      @admin.change_unit_kind(basket, @crew, effective_on: "2026-12-14")
      supplied_again(from: "2026-12-20", to: "2026-12-25")
      cause_id = OrgUnitActivity.where(event_type: "UnitKindChanged", unit_id: basket).order(:position).last.cause_id
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_actor)
      refused = "HiBob supplied Region units on 2026-12-20"

      assert_equal refused, change_back.group_refusal(cause_id)
      assert_equal refused, assert_raises(RuntimeError) { change_back.change_back_group(cause_id) }.message
    end
  end

  context "a structure's units changing type" do
    setup do
      @group = SecureRandom.uuid_v7
      @commerce = create_unit("Commerce", @tribe, on: "2026-12-01")
      @payments = create_unit("Payments", @team, on: "2026-12-01", parent_id: @commerce)
      @admin.declare_structure(@commerce, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                          conversion: { @team => @group }, effective_on: "2026-12-02")
    end

    should "refuse a withdrawal that turns a unit into a type an HRIS supplied on its date" do
      error = assert_raises(RuntimeError) { withdraw(on: "2026-12-05") }
      assert_equal "Crew came from HiBob on 2026-12-05, so no unit here can change to it", error.message
    end

    should "accept a withdrawal into a type Espalia held from its date" do
      assert_nothing_raised { withdraw(on: "2026-12-12") }
    end
  end

  context "changing a structure's declaration back" do
    setup do
      @group = SecureRandom.uuid_v7
      @commerce = create_unit("Commerce", @tribe, on: "2026-12-01")
      @basket = create_unit("Basket", @region, on: "2026-12-12", parent_id: @commerce)
      @admin.declare_structure(@commerce, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                          conversion: { @region => @group }, effective_on: "2026-12-14")
    end

    should "refuse to give a unit back a type an HRIS supplied on a day the change holds" do
      supplied_again(from: "2026-12-20", to: "2026-12-25")
      error = assert_raises(RuntimeError) { change_declaration_back(on: "2026-12-16") }
      assert_equal "Region came from HiBob on 2026-12-20, so no unit here can change to it", error.message
    end

    should "give a unit back a type Espalia held on every day the change holds" do
      assert_nothing_raised { change_declaration_back(on: "2026-12-16") }
    end

    should "refuse the change back in its preview as its write does" do
      supplied_again(from: "2026-12-20", to: "2026-12-25")
      cause_id = OrgUnitActivity.find_by!(event_type: "TaxonomyDefined", unit_id: @commerce).cause_id
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_actor)
      refused = "Region came from HiBob on 2026-12-20, so no unit here can change to it"

      assert_equal refused, change_back.group_refusal(cause_id)
      assert_equal refused, assert_raises(RuntimeError) { change_back.change_back_group(cause_id) }.message
    end

    should "offer the change back in its preview when Espalia held the type on every day" do
      cause_id = OrgUnitActivity.find_by!(event_type: "TaxonomyDefined", unit_id: @commerce).cause_id

      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_actor)

      assert_nil change_back.group_refusal(cause_id)
      assert_nothing_raised { change_back.change_back_group(cause_id) }
      assert_equal @region, OrgUnit.find(@basket).level_id
    end
  end

  context "changing back a move between structures" do
    setup do
      @group = SecureRandom.uuid_v7
      @commerce = create_unit("Commerce", @tribe, on: "2026-12-01")
      @admin.declare_structure(@commerce, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                          conversion: {}, effective_on: "2026-12-02")
      @basket = create_unit("Basket", @region, on: "2026-12-12")
      @admin.move_unit(@basket, @commerce, conversion: { @region => @group }, effective_on: "2026-12-14")
      @cause_id = OrgUnitActivity.where(event_type: "UnitMoved", unit_id: @basket).order(:position).last.cause_id
    end

    should "refuse the change back in its preview as its write does" do
      supplied_again(from: "2026-12-20", to: "2026-12-25")
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_actor)
      refused = "Region came from HiBob on 2026-12-20, so no unit here can change to it"

      assert_equal refused, change_back.group_refusal(@cause_id)
      assert_equal refused, assert_raises(RuntimeError) { change_back.change_back_group(@cause_id) }.message
    end

    should "offer the change back in its preview when Espalia held the type on every day" do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_actor)

      assert_nil change_back.group_refusal(@cause_id)
      assert_nothing_raised { change_back.change_back_group(@cause_id) }
      assert_equal @region, OrgUnit.find(@basket).level_id
    end
  end

  context "changing back a declaration over two types" do
    setup do
      @group = SecureRandom.uuid_v7
      @commerce = create_unit("Commerce", @tribe, on: "2026-12-01")
      @shelf = create_unit("Shelf", @crew, on: "2026-12-12", parent_id: @commerce)
      @basket = create_unit("Basket", @region, on: "2026-12-12", parent_id: @commerce)
      @admin.declare_structure(@commerce, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                          conversion: { @region => @group, @crew => @group }, effective_on: "2026-12-14")
    end

    should "name the earliest day an HRIS supplied any type it gives back, not the first type's day" do
      @system.set_kind_parents(@region, parent_ids: [], top: true, effective_on: "2026-12-15")
      @system.set_level_provider(@region, "hibob", field: "work.region", effective_on: "2026-12-15")
      @system.set_kind_parents(@crew, parent_ids: [], top: true, effective_on: "2026-12-20")
      @system.set_level_provider(@crew, "hibob", field: "work.crew", effective_on: "2026-12-20")
      @system.hand_back_level(@crew, effective_on: "2026-12-22")
      @system.set_kind_parents(@crew, parent_ids: [ @tribe ], top: false, effective_on: "2026-12-22")
      @system.hand_back_level(@region, effective_on: "2026-12-25")
      @system.set_kind_parents(@region, parent_ids: [ @tribe ], top: true, effective_on: "2026-12-25")

      error = assert_raises(RuntimeError) { change_declaration_back(on: "2026-12-16", back_to: { @shelf => @crew, @basket => @region }) }
      assert_equal "Region came from HiBob on 2026-12-16, so no unit here can change to it", error.message
    end
  end

  context "creating a unit across a withdrawal" do
    setup do
      @group = SecureRandom.uuid_v7
      @commerce = create_unit("Commerce", @tribe, on: "2026-12-01")
      @admin.declare_structure(@commerce, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                          conversion: {}, effective_on: "2026-12-12")
      @admin.withdraw_structure(@commerce, conversion: {}, effective_on: "2026-12-16")
    end

    should "refuse a withdrawn type an HRIS supplied on a day the withdrawn side holds" do
      supplied_again(from: "2026-12-20", to: "2026-12-25")
      error = assert_raises(RuntimeError) { create_held }
      assert_equal "The rules above Commerce's structure changed on 2026-12-20, so date the creation then or later", error.message
    end

    should "accept a withdrawn type Espalia held on every day the withdrawn side holds" do
      assert_nothing_raised { create_held }
    end

    should "refuse a held move into a withdrawn type an HRIS supplied on a day the withdrawn side holds" do
      supplied_again(from: "2026-12-20", to: "2026-12-25")
      error = assert_raises(RuntimeError) { move_held }
      assert_equal "The rules above Commerce's structure changed on 2026-12-20, so date the move then or later", error.message
    end

    should "accept a held move into a withdrawn type Espalia held on every day the withdrawn side holds" do
      assert_nothing_raised { move_held }
    end
  end

  private

  def move_held
    ledger = create_unit("Ledger", @team, on: "2026-12-01", parent_id: create_unit("Core", @tribe, on: "2026-12-01"))
    @admin.move_unit(ledger, @commerce, conversion: { @team => @group }, withdrawn_conversion: { @team => @region }, effective_on: "2026-12-14")
  end

  def create_held
    @admin.create_unit(SecureRandom.uuid_v7, "Fold", level_id: @group, parent_id: @commerce, withdrawn_level_id: @region, effective_on: "2026-12-14")
  end

  def change_declaration_back(on:, back_to: { @basket => @region })
    declared = structure_events.select { it.is_a?(OrgGraph::Events::TaxonomyDefined) && it.data[:structure_unit_id] == @commerce }.last
    kinds = back_to.to_h do |unit_id, level_id|
      kind = structure_events.select { it.is_a?(OrgGraph::Events::UnitKindChanged) && it.data[:unit_id] == unit_id }.last
      [ unit_id, { level_id:, changed_back_id: kind.event_id } ]
    end
    @admin.change_declaration_back(@commerce, kinds:, changed_back_id: declared.event_id, effective_on: on)
  end

  def structure_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant)).to_a
  end

  def withdraw(on:)
    @admin.withdraw_structure(@commerce, conversion: { @group => @crew }, effective_on: on)
  end

  # HiBob supplies Region again between the two days.
  def supplied_again(from:, to:)
    @system.set_kind_parents(@region, parent_ids: [], top: true, effective_on: from)
    @system.set_level_provider(@region, "hibob", field: "work.region", effective_on: from)
    @system.hand_back_level(@region, effective_on: to)
    @system.set_kind_parents(@region, parent_ids: [ @tribe ], top: true, effective_on: to)
  end

  def create_unit(name, level_id, on:, **options)
    SecureRandom.uuid_v7.tap { @system.create_unit(it, name, level_id:, effective_on: on, **options) }
  end
end
