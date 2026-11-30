# frozen_string_literal: true

# The admin shell for an admin, the app's own for anyone else.
class Views::Tenant::OrgGraph::Shell < Views::Base
  # @param viewer [OrgGraphPolicy::Viewer]
  # @param user [User]
  # @param current_tenant [Tenant]
  # @param tenants [Array<Tenant>]
  def initialize(viewer:, user:, current_tenant:, tenants: [])
    @viewer = viewer
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
  end

  def view_template(&)
    layout = if @viewer.admin?
      Components::Shell::TenantAdminLayout.new(active_section: :org_graph, user: @user, current_tenant: @current_tenant, tenants: @tenants)
    else
      Components::Shell::PageLayout.new(user: @user, current_tenant: @current_tenant, tenants: @tenants)
    end
    render(layout, &)
  end
end
