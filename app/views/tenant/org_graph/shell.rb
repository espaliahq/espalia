# frozen_string_literal: true

# The admin shell for an admin, the app's own for anyone else.
class Views::Tenant::OrgGraph::Shell < Views::Base
  # @param viewer [OrgGraphPolicy::Viewer] whose rights pick the shell
  # @param user [User] the signed-in account, for the user menu
  # @param current_tenant [Tenant] the active tenant
  # @param tenants [Array<Tenant>] the account's tenants, for the switcher
  def initialize(viewer:, user:, current_tenant:, tenants: [])
    @viewer = viewer
    @user = user
    @current_tenant = current_tenant
    @tenants = tenants
  end

  # Renders the page inside the shell that suits the viewer.
  #
  # @yield the page's content
  def view_template(&)
    layout = if @viewer.admin?
      Components::Shell::TenantAdminLayout.new(active_section: :org_graph, user: @user, current_tenant: @current_tenant, tenants: @tenants)
    else
      Components::Shell::PageLayout.new(user: @user, current_tenant: @current_tenant, tenants: @tenants)
    end
    render(layout, &)
  end
end
