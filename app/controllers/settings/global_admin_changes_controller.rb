# frozen_string_literal: true

# The Global admin audit page, for global admins only. It reads through the same
# Operation as the `system_global_admin_changes` tool.
class Settings::GlobalAdminChangesController < ApplicationController
  before_action :authenticate_user!

  # GET /settings/global_admin_changes
  def index
    authorize GlobalAdminChange

    result = Operations::System::GlobalAdminChanges.call(context: pundit_user, params: { page: params[:page].to_i })
    render Views::Settings::GlobalAdminChanges::IndexView.new(
      **result, user: current_user, current_tenant: ActsAsTenant.current_tenant, tenants: ActsAsTenant.without_tenant { current_user.tenants.to_a }
    )
  end
end
