# frozen_string_literal: true

require "test_helper"

# Settings and the MCP tools reach the same Operations, but the controllers
# check rights before calling them ([#511](https://github.com/espaliahq/espalia/issues/511)).
# Each caller must get the same answer from both, for the organisation's
# structure and a unit's own.
class Tenant::OrgGraphSettings::StructureRightsParityTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @tribe_id = SecureRandom.uuid_v7
    @team_id = SecureRandom.uuid_v7
    @pod_id = SecureRandom.uuid_v7
    @payments_id = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      @callers = {
        admin: create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)),
        editor: create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant)),
        "owner's manager": create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant)),
        member: create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
      }
      owner = create(:person, tenant: @tenant, manager: @callers[:"owner's manager"].person)
      @callers[:owner] = create(:tenant_user, tenant: @tenant, role: :member, person: owner)

      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.define_taxonomy([ { level_id: @tribe_id, name: "Tribe" }, { level_id: @team_id, name: "Team" } ], effective_on: Date.current)
      commerce_id = SecureRandom.uuid_v7
      structure.create_unit(commerce_id, "Commerce", level_id: @tribe_id, effective_on: Date.current)
      structure.create_unit(@payments_id, "Payments", level_id: @team_id, parent_id: commerce_id, effective_on: Date.current)
      structure.add_unit_owner(@payments_id, owner.id, effective_on: Date.current)
      OrgGraph::StructureCommandHandler.new(actor: context_for(@callers[:admin])).declare_structure(
        @payments_id, levels: [ { level_id: @pod_id, name: "Pod", parent_level_ids: [ @pod_id ], top: true } ],
                      conversion: {}, effective_on: Date.current
      )
    end
  end

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def operation_allows?(tenant_user, operation, params)
    ActsAsTenant.with_tenant(@tenant) { operation.call(context: context_for(tenant_user), params:) }
    true
  rescue OrgGraph::Authorization::Refused
    false
  end

  # Settings refuses an editor, so its redirect would leave an alert behind.
  # Home shows and clears the flash, so the next write starts clean.
  def web_allows?
    assert_response :redirect
    allowed = response.location != root_url && flash[:notice].present? && flash[:alert].blank?
    get root_path
    assert_response :success
    allowed
  end

  should "give each caller the same answer in Settings and through the Operations, in either structure" do
    structures = { "the organisation's" => [ {}, @team_id, [ @tribe_id ] ], "Payments' own" => [ { structure_unit_id: @payments_id }, @pod_id, [ @pod_id ] ] }
    answers = @callers.to_h do |name, tenant_user|
      sign_in tenant_user.user
      found = structures.to_h do |label, (scope, level_id, parent_ids)|
        post tenant_org_graph_settings_levels_path, params: { name: "Web #{name}", **scope }
        web_add = web_allows?
        patch tenant_org_graph_settings_kind_parent_path(level_id), params: { parent_ids:, top: "1", **scope }
        web_rule = web_allows?
        operation_add = operation_allows?(tenant_user, Operations::OrgGraph::AddLevel, { name: "Tool #{name}", **scope })
        operation_rule = operation_allows?(tenant_user, Operations::OrgGraph::SetKindParents, { level_id:, parent_ids:, top: true, **scope })

        assert_equal [ web_add, web_rule ], [ operation_add, operation_rule ], "#{name} in #{label} structure: web vs MCP"
        [ label, web_add && web_rule ]
      end
      sign_out tenant_user.user
      [ name, found ]
    end

    assert_equal({ admin: [ true, true ], editor: [ true, true ], "owner's manager": [ false, true ], member: [ false, false ], owner: [ false, true ] },
                 answers.transform_values(&:values))
  end
end
