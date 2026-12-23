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

  private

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
