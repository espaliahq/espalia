# frozen_string_literal: true

require "test_helper"

# Letting held leavings through over MCP waits for approval in the app, and
# runs as the membership the approval checked.
class HrisLeavingsConfirmationApprovalTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  setup do
    @tenant = create(:tenant, :with_hibob_config, hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                              org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
    @tenant.hris_config.last_synced_at = 1.week.ago
    @tenant.save!
    @hold = ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40, people_digest: "e" * 64)
    end
    @application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                            scopes: "read write", confidential: false)
  end

  def account(role, **)
    user = create(:user, **)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user:, role:, person: create(:person, tenant: @tenant)) }
    user
  end

  def ask_over_mcp(user)
    token = Mcp::AccessToken.create!(application: @application, resource_owner_id: user.id, tenant_id: @tenant.id,
                                     scopes: "read write", expires_in: 3600)
    post mcp_server_path,
         params: { jsonrpc: "2.0", id: 1, method: "tools/call",
                   params: { name: "integrations_confirm_hris_leavings",
                             arguments: { hold_id: @hold.id, confirm_would_leave: 7, confirm_employed: 40, confirm_missing: 4,
                                          confirm_inactive: 3, confirm_first_seen_on: @hold.first_seen_on.iso8601,
                                          confirm_held_version: @hold.held_version } } }.to_json,
         headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
    Mcp::PendingApproval.find(JSON.parse(response.body).dig("result", "meta", "approvalId"))
  end

  def confirmation = ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.sole }

  # The approval row, locked, refuses to be marked approved, so the operation's work rolls back.
  def failing_lock
    real_lock = Mcp::PendingApproval.method(:lock)
    lambda do |*args|
      real_lock.call(*args).tap do |relation|
        relation.define_singleton_method(:find) do |*ids|
          super(*ids).tap { |row| row.define_singleton_method(:update!) { |*| raise ActiveRecord::StatementInvalid, "refused" } }
        end
      end
    end
  end

  should "wait for an admin's approval, then record that admin as the confirmer and queue a sync" do
    admin = account(:admin)
    approval = ask_over_mcp(admin)
    assert_not ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.exists? }

    sign_in admin
    assert_enqueued_with(job: HrisSyncJob) { post approve_mcp_approval_path(approval) }

    assert_equal [ "approved", admin.id ], [ approval.reload.status, confirmation.confirmed_by_user_id ]
  end

  should "queue no sync when the approval fails after the confirmation, as nothing it did commits" do
    admin = account(:admin)
    approval = ask_over_mcp(admin)
    sign_in admin

    assert_no_enqueued_jobs(only: HrisSyncJob) do
      Mcp::PendingApproval.stub(:lock, failing_lock) { post approve_mcp_approval_path(approval) }
    end

    assert_equal "Could not execute operation. The error has been logged.", flash[:alert]
    assert_not_equal "approved", approval.reload.status
    assert_not ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.exists? }
  end

  should "refuse a member's approval, and record nothing" do
    member = account(:member)
    approval = ask_over_mcp(member)

    sign_in member
    post approve_mcp_approval_path(approval)

    assert_equal "You are not authorized to perform this operation.", flash[:alert]
    assert_not ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.exists? }
  end

  should "refuse an admin whose membership is no longer admitted by the time they approve" do
    admin = account(:admin)
    approval = ask_over_mcp(admin)
    ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by(user: admin).person.update!(status: "inactive") }

    sign_in admin
    post approve_mcp_approval_path(approval)

    assert_not_equal "approved", approval.reload.status
    assert_not ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.exists? }
  end
end
