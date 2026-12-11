# frozen_string_literal: true

# The Org Graph's settings screen
# ([#126](https://github.com/espaliahq/espalia/issues/126)), for admins and
# editors ([#781](https://github.com/espaliahq/espalia/issues/781)). It reads through
# the Operations the MCP server shares, and each panel's writes have a
# controller of their own under {Tenant::OrgGraphSettings}.
class Tenant::OrgGraphSettingsController < ApplicationController
  # GET /tenant/org_graph/settings
  def show
    authorize :org_graph, :edit_settings?
    panels = visible_panels
    render Views::Tenant::OrgGraph::SettingsView.new(
      sources: Operations::OrgGraph::Sources.call(context: pundit_user, params: {}),
      panels:,
      editors: (Operations::OrgGraph::Editors.call(context: pundit_user, params: {}) if panels[:editors]),
      editor_candidates: panels[:editors] ? editor_candidates : [],
      forgetting: (forgetting(panels) if panels[:forgetting]),
      can_edit_taxonomy: policy(:org_graph).edit_taxonomy?,
      viewer: OrgGraphPolicy::Viewer.new(policy(:org_graph)),
      user: current_user,
      current_tenant: ActsAsTenant.current_tenant,
      tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a }
    )
  end

  private

  # Each panel shows when the viewer may make its writes. Forgetting has
  # two, so it shows for either, with each form under its own predicate.
  #
  # @return [Hash{Symbol => Boolean}]
  def visible_panels
    tenant = policy(ActsAsTenant.current_tenant)
    retention = tenant.update_retention_period?
    forget = tenant.forget_person?
    {
      sources: policy(:org_graph).choose_source?,
      handover: policy(:integrations).hand_over_hris_level?,
      editors: tenant.manage_org_graph_editors?,
      forgetting: retention || forget,
      retention:,
      forget:
    }
  end

  # @param panels [Hash{Symbol => Boolean}]
  # @return [Hash] the Forgetting panel's settings, key and which of its forms show
  def forgetting(panels)
    {
      settings: TenantRetentionSetting.for(ActsAsTenant.current_tenant), key_set: OrgGraph::Forgetting.key.present?,
      can_set_retention: panels[:retention], can_forget: panels[:forget]
    }
  end

  # Members still in the organisation who aren't editors yet.
  #
  # @return [Array<Person>]
  def editor_candidates
    Person.active.where(id: TenantUser.where(role: :member, org_graph_editor: false).select(:person_id))
          .order(:name).to_a
  end
end
