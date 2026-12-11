# frozen_string_literal: true

require "test_helper"

# End-to-end test for the in-app approval handoff. Asserts that:
#   - an MCP tools/call against an :in_app Operation does NOT execute it;
#     it persists a PendingApproval row and returns an approval URL
#   - opening the URL as the same user renders the review page
#   - POST approve runs the deferred Operation and stamps the row
#   - POST reject marks the row without execution
#   - a different signed-in user can't open someone else's approval URL
#
# Whoami is hijacked into a :write + :in_app op so we don't need to ship
# a real high-stakes Operation purely to exercise this flow.
class McpInAppApprovalTest < ActionDispatch::IntegrationTest
  include McpRequestCredentialsHelpers
  include Devise::Test::IntegrationHelpers

  # Serializes the Whoami category/approval override within a single
  # process. Rails 8's default parallel test runner forks workers (each
  # has isolated class constants), so cross-process leakage isn't an
  # issue — but if anyone switches to thread-based parallelization later
  # this guard prevents tests reading half-mutated Whoami metadata.
  WHOAMI_OVERRIDE_MUTEX = Mutex.new

  setup do
    @user = create(:user, password: "password123")
    @tenant = create(:tenant, name: "Workspace A")

    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant, email: @user.email, name: "Alice")
      @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: @person, role: :member)
    end

    @application = Mcp::Application.create!(
      name: "Test MCP Client",
      redirect_uri: "https://client.example/callback",
      scopes: "read write",
      confidential: false
    )

    @token = Mcp::AccessToken.create!(
      application: @application,
      resource_owner_id: @user.id,
      tenant_id: @tenant.id,
      scopes: "read write",
      expires_in: 3600
    )

    # Re-tag Whoami as a write op that requires in-app approval for the
    # duration of this test class. perform stays read-only — we just want
    # to exercise the routing.
    WHOAMI_OVERRIDE_MUTEX.lock
    @whoami = Operations::System::Whoami
    @original_category = @whoami.instance_variable_get(:@category)
    @original_approval = @whoami.instance_variable_get(:@approval)
    @whoami.instance_variable_set(:@category, :write)
    @whoami.instance_variable_set(:@approval, :in_app)
  end

  teardown do
    @whoami.instance_variable_set(:@category, @original_category)
    @whoami.instance_variable_set(:@approval, @original_approval)
  ensure
    WHOAMI_OVERRIDE_MUTEX.unlock if WHOAMI_OVERRIDE_MUTEX.owned?
  end

  def post_mcp(body, token: @token.token)
    post mcp_server_path,
      params: body.to_json,
      headers: {
        "Content-Type" => "application/json",
        "Authorization" => "Bearer #{token}"
      }
  end

  context "MCP tools/call against an :in_app Operation" do
    should "create a pending approval and return an approval URL instead of executing" do
      assert_difference -> { Mcp::PendingApproval.count }, 1 do
        post_mcp({
          jsonrpc: "2.0", id: 1, method: "tools/call",
          params: { name: "system_whoami", arguments: {} }
        })
      end

      assert_response :success
      body = JSON.parse(response.body)
      assert_match(/Approval required/, body.dig("result", "content", 0, "text"))
      assert_match(%r{/mcp/approvals/}, body.dig("result", "content", 0, "text"))
      assert body.dig("result", "meta", "approvalId").present?
      assert_match(%r{/mcp/approvals/}, body.dig("result", "meta", "approvalUrl"))

      approval = Mcp::PendingApproval.last
      assert_equal @user.id, approval.user_id
      assert_equal @tenant.id, approval.tenant_id
      assert_equal @application.id, approval.client_application_id
      assert_equal "Operations::System::Whoami", approval.operation_class
      assert_equal "pending", approval.status
    end
  end

  context "GET /mcp/approvals/:id" do
    setup do
      @approval = as_mcp_call_by(@user, @application, tenant: @tenant) { Mcp::PendingApproval.create!(
        user: @user, tenant: @tenant, client_application: @application,
        operation_class: "Operations::System::Whoami", arguments: {},
        expires_at: Time.current + 1.hour
      ) }
    end

    should "render the review page for the requesting user" do
      sign_in @user
      get mcp_approval_path(@approval)

      assert_response :success
      assert_match "MCP approval request", response.body
      assert_match "Test MCP Client", response.body
      assert_match "system_whoami", response.body
    end

    should "block another user from opening the approval URL" do
      other_user = create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: other_user, role: :member) }

      sign_in other_user
      get mcp_approval_path(@approval)

      assert_redirected_to root_path
      assert_match(/Not found/, flash[:alert])
    end
  end

  context "POST /mcp/approvals/:id/approve" do
    setup do
      @approval = as_mcp_call_by(@user, @application, tenant: @tenant) { Mcp::PendingApproval.create!(
        user: @user, tenant: @tenant, client_application: @application,
        operation_class: "Operations::System::Whoami", arguments: {},
        expires_at: Time.current + 1.hour
      ) }
      sign_in @user
    end

    should "execute the deferred Operation and stamp the row" do
      post approve_mcp_approval_path(@approval)

      assert_redirected_to mcp_approval_path(@approval)
      @approval.reload
      assert_equal "approved", @approval.status
      assert @approval.executed_at.present?
      assert @approval.result_payload["value"].is_a?(Hash), "result not captured"
    end

    # A row minted before the operation's input rules tightened: the arguments
    # were valid when submitted and aren't now. The blanket rescue would say
    # "Could not execute operation", leaving the user with no idea why.
    should "surface a ParameterError's own message rather than the generic alert" do
      stale = as_mcp_call_by(@user, @application, tenant: @tenant) { Mcp::PendingApproval.create!(
        user: @user, tenant: @tenant, client_application: @application,
        operation_class: "Operations::Frameworks::AddCollaborator",
        arguments: { framework_id: "fw_1", person_id: "p_1", role: "editor", scope_id: "cap_1" },
        expires_at: Time.current + 1.hour
      ) }

      post approve_mcp_approval_path(stale)

      assert_redirected_to mcp_approval_path(stale)
      assert_match(/editor is framework-wide/, flash[:alert])
      assert_equal "pending", stale.reload.status
    end

    should "refuse re-approval after it has already been resolved" do
      @approval.update!(status: :rejected)
      post approve_mcp_approval_path(@approval)

      assert_redirected_to mcp_approval_path(@approval)
      assert_match(/Already rejected/, flash[:alert])
      @approval.reload
      assert_equal "rejected", @approval.status # untouched
    end

    # The membership ends after the approval passed its admission check: the
    # account's global admin flag alone must not carry the operation through.
    should "refuse a global admin whose membership ends during the approval, and run nothing" do
      @user.update!(global_admin: true, global_admin_source: "seed")
      approval = as_mcp_call_by(@user, @application, tenant: @tenant) { Mcp::PendingApproval.create!(
        user: @user, tenant: @tenant, client_application: @application,
        operation_class: "Operations::OrgGraph::UpdateStalenessThreshold", arguments: { staleness_days: 30 },
        expires_at: Time.current + 1.hour
      ) }
      ActsAsTenant.without_tenant { TenantUser.where(id: @tenant_user.id).delete_all }

      @user.define_singleton_method(:admitted_to?) { |_tenant| true }
      post approve_mcp_approval_path(approval)

      assert_redirected_to mcp_approval_path(approval)
      assert_equal ApplicationController::CHOOSE_TENANT_MESSAGE, flash[:alert]
      assert_equal "pending", approval.reload.status
      assert_nil approval.executed_at
      assert_equal OrgGraphConfig::DEFAULT_STALENESS_DAYS, @tenant.reload.org_graph_config.staleness_days
    end
  end

  context "POST /mcp/approvals/:id/reject" do
    setup do
      @approval = as_mcp_call_by(@user, @application, tenant: @tenant) { Mcp::PendingApproval.create!(
        user: @user, tenant: @tenant, client_application: @application,
        operation_class: "Operations::System::Whoami", arguments: {},
        expires_at: Time.current + 1.hour
      ) }
      sign_in @user
    end

    should "mark the row rejected without executing" do
      post reject_mcp_approval_path(@approval)

      assert_redirected_to mcp_approval_path(@approval)
      @approval.reload
      assert_equal "rejected", @approval.status
      assert_nil @approval.executed_at
    end
  end
end
