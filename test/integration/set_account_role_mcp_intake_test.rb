# frozen_string_literal: true

require "test_helper"

# tenants_set_account_role names its account by exactly one id. A call with
# neither or both is refused when it arrives, before an approval link is made.
class SetAccountRoleMcpIntakeTest < ActionDispatch::IntegrationTest
  setup do
    @tenant = create(:tenant)
    @application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                            scopes: "read write", confidential: false)
    @user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @user, role: :admin, person: create(:person, tenant: @tenant))
      @member = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant), role: :member)
      @personless = create(:tenant_user, tenant: @tenant, person: nil, role: :member)
    end
  end

  should "refuse neither id and both ids without making an approval" do
    {
      { role: "admin" } => "give a person_id, or an account_id",
      { role: "admin", person_id: @member.person_id, account_id: @personless.id } => "not both"
    }.each do |arguments, refusal|
      assert_no_difference -> { Mcp::PendingApproval.count } do
        body = ask_over_mcp(arguments)

        assert_equal(-32_602, body.dig("error", "code"), arguments.inspect)
        assert_match refusal, body.dig("error", "message")
      end
    end
  end

  should "make an approval for one id" do
    assert_difference -> { Mcp::PendingApproval.count }, 1 do
      ask_over_mcp({ role: "admin", account_id: @personless.id })
    end
  end

  private

  def ask_over_mcp(arguments)
    token = Mcp::AccessToken.create!(application: @application, resource_owner_id: @user.id, tenant_id: @tenant.id,
                                     scopes: "read write", expires_in: 3600)
    post mcp_server_path,
         params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "tenants_set_account_role", arguments: } }.to_json,
         headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
    assert_response :success
    JSON.parse(response.body)
  end
end
