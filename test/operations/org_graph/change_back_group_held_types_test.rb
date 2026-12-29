# frozen_string_literal: true

require "test_helper"

# A retirement changed back with a choice for a type another structure held since
# ([#1132](https://github.com/espaliahq/espalia/issues/1132)).
class Operations::OrgGraph::ChangeBackGroupHeldTypesTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @admin = as_tenant { create(:tenant_user, tenant: @tenant, role: :admin) }
    context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: nil)
    system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    admin = OrgGraph::StructureCommandHandler.new(actor: context)
    start = Date.current - 10
    retired_on = Date.current - 2
    tribe, @group = Array.new(2) { SecureRandom.uuid_v7 }
    @checkout, @basket, hub = Array.new(3) { SecureRandom.uuid_v7 }
    as_tenant do
      system.add_level(tribe, "Tribe", effective_on: start)
      system.create_unit(@checkout, "Checkout", level_id: tribe, effective_on: start)
      system.create_unit(hub, "Hub", level_id: tribe, effective_on: start)
      admin.declare_structure(@checkout, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                         conversion: {}, effective_on: start)
      admin.declare_structure(hub, levels: [ { level_id: SecureRandom.uuid_v7, name: "Band", parent_level_ids: [], top: true } ],
                                   conversion: {}, effective_on: start)
      system.create_unit(@basket, "Basket", level_id: @group, parent_id: @checkout, effective_on: start)
      planned = OrgGraph::StructureCommandHandler.new(actor: context, cause_id: "plan-apply")
      planned.retire_unit(@basket, effective_on: retired_on)
      planned.retire_unit(@checkout, effective_on: retired_on)
      admin.add_level(@group, "Group", effective_on: retired_on + 1, structure_unit_id: hub)
      admin.remove_level(@group, effective_on: Date.current, structure_unit_id: hub)
    end
  end

  should "bring the held type back under a new id, with the unit of it that comes back" do
    result = run_op(cause_id: "plan-apply", held_types: { @group.upcase => "new_id" })

    assert_equal [ @basket, @checkout ].sort, result[:unit_ids].sort
    renamed = as_tenant { OrgTaxonomyLevel.find_by!(structure_unit_id: @checkout, name: "Group").id }
    assert_not_equal @group, renamed
    assert_equal renamed, as_tenant { OrgUnit.find(@basket).level_id }
  end

  should "refuse, with the reason, a change back that leaves no choice for the held type" do
    error = assert_raises(Operations::Base::ParameterError) { run_op(cause_id: "plan-apply") }

    assert_match(/\. Change it back without Group, or with Group under a new id\z/, error.message)
    assert as_tenant { OrgUnit.find(@checkout).retired? }
  end

  should "list the held type in the activity, for the change back to choose by" do
    context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: nil)
    activity = as_tenant { Operations::OrgGraph::Activity.call(context:, params: { unit_id: @checkout }) }
    group = activity[:groups].find { it[:cause_id] == "plan-apply" }

    assert_equal [ { level_id: @group, name: "Group", can_leave_out: false } ], group[:held_types_on_change_back]
    choices = group[:held_types_on_change_back].to_h { [ it[:level_id], "new_id" ] }
    assert_equal [ @basket, @checkout ].sort, run_op(cause_id: "plan-apply", held_types: choices)[:unit_ids].sort
  end

  should "refuse a choice that is neither leave_out nor new_id" do
    error = assert_raises(Operations::Base::ParameterError) { run_op(cause_id: "plan-apply", held_types: { @group => "keep" }) }

    assert_equal "held_types takes leave_out or new_id for each type", error.message
  end

  private

  def run_op(params)
    context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: nil)
    as_tenant { Operations::OrgGraph::ChangeBackGroup.call(context:, params:) }
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
