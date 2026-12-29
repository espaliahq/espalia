# frozen_string_literal: true

require "test_helper"

# A domain refusal reaches the MCP client as a refusal it can read: from the
# call itself, or from the approval it was queued behind.
class McpRefusalsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @admin = create(:user, password: "password123")
    @application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                            scopes: "read write", confidential: false)

    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin, role: :admin, person: create(:person, tenant: @tenant, email: @admin.email))

      @framework_id = SecureRandom.uuid_v7
      @category_id = SecureRandom.uuid_v7
      handler = Frameworks::CommandHandler.new
      handler.create_framework(@framework_id, "Eng")
      handler.add_capability_category(@framework_id, @category_id, "Thinking")
      handler.add_capability(@framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7, @category_id, "Critical Thinking")
      handler.publish_version(@framework_id, "seed")
      handler.start_draft(@framework_id, 2, SecureRandom.uuid_v7)
    end
  end

  def call_tool(name, arguments)
    token = Mcp::AccessToken.create!(application: @application, resource_owner_id: @admin.id, tenant_id: @tenant.id,
                                     scopes: "read write", expires_in: 3600)
    post mcp_server_path,
         params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name:, arguments: } }.to_json,
         headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
    JSON.parse(response.body)
  end

  should "give an aggregate's refusal to the client as a refusal with its reason" do
    body = call_tool("frameworks_archive_category", { framework_id: @framework_id, category_id: @category_id })

    assert_equal(-32_602, body.dig("error", "code"))
    assert_match(/active capability/, body.dig("error", "message"))
  end

  should "refuse thresholds out of order at the call, before anything is queued" do
    assert_no_difference -> { ActsAsTenant.without_tenant { Mcp::PendingApproval.count } } do
      body = call_tool("frameworks_configure_scoring_thresholds",
                       { framework_id: @framework_id, underperforming_threshold: 0.9, mastery_threshold: 0.5 })

      assert_equal(-32_602, body.dig("error", "code"))
      assert_match(/must be ordered/, body.dig("error", "message"))
    end
  end

  should "close an approval its operation refuses to run, with the reason, so it can't be approved again" do
    body = call_tool("frameworks_configure_scoring_thresholds",
                     { framework_id: @framework_id, meeting_expectation_threshold: 1.234 })
    approval = ActsAsTenant.without_tenant { Mcp::PendingApproval.find(body.dig("result", "meta", "approvalId")) }
    sign_in @admin

    post approve_mcp_approval_path(approval)
    assert_equal "refused", approval.reload.status
    assert_match(/must be below 1000/, approval.refusal)
    assert_nil approval.executed_at

    post approve_mcp_approval_path(approval)
    assert_equal "Already refused: #{approval.refusal}", flash[:alert]

    get mcp_approval_path(approval)
    assert_select "[role=alert]", text: /Not run: .*must be below 1000/
    assert_select "form[action='#{approve_mcp_approval_path(approval)}']", count: 0
  end

  should "leave an approval pending when its refusal goes away by itself" do
    body = call_tool("frameworks_configure_scoring_thresholds", { framework_id: @framework_id })
    approval = ActsAsTenant.without_tenant { Mcp::PendingApproval.find(body.dig("result", "meta", "approvalId")) }
    sign_in @admin

    limited = ->(**) { raise Operations::Base::TemporaryError, "The HRIS is limiting requests just now. Try again in a minute." }
    Operations::Frameworks::ConfigureScoringThresholds.stub(:call, limited) { post approve_mcp_approval_path(approval) }

    assert_equal "pending", approval.reload.status
    assert_match(/limiting requests/, flash[:alert])

    post approve_mcp_approval_path(approval)
    assert_equal "approved", approval.reload.status
  end
end
