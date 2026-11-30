# frozen_string_literal: true

require "test_helper"

class Mcp::PendingApprovalTest < ActiveSupport::TestCase
  include McpRequestCredentialsHelpers

  setup do
    @user = create(:user)
    @tenant = create(:tenant)
    @membership = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user) }
    @application = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    @token = Mcp::AccessToken.create!(application: @application, resource_owner_id: @user.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end

  should "store an approval from a live token in a tenant the account is admitted to" do
    assert as_mcp_call_with(@token) { approval }.persisted?
  end

  should "refuse an approval from a live token in a tenant the account is no longer admitted to" do
    TenantUser.unscoped.where(id: @membership.id).update_all(forgotten_at: Time.current, user_id: nil)

    assert_raises(Mcp::RequestCredentials::Replaced) { as_mcp_call_with(@token) { approval } }
  end

  private

  def approval
    Mcp::PendingApproval.create!(user: @user, tenant: @tenant, client_application: @application,
                                 operation_class: "Operations::System::Whoami", arguments: {}, expires_at: 1.hour.from_now)
  end
end
