# frozen_string_literal: true

require "test_helper"

# A tenant admits an account only while its person there has not left. Each
# route that acts as an account is checked here against a left person.
class LeaverAccessTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper
  include McpRequestCredentialsHelpers

  PASSWORD = "password123"

  setup do
    @tenant = create(:tenant, name: "Workspace A")
    @account = create(:user, email: "leaver@example.com", password: PASSWORD)
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant, email: @account.email, status: "active")
      @membership = create(:tenant_user, tenant: @tenant, user: @account, person: @person)
    end
  end

  context "signing in" do
    should "refuse a proven password once the person has left, and say access has ended" do
      leave!

      sign_in_with(PASSWORD)
      follow_redirect!

      assert_match I18n.t("devise.failure.access_ended"), response.body
      get root_path
      assert_redirected_to new_user_session_path
    end

    should "answer a wrong password for a leaver exactly as for an unknown address" do
      leave!
      sign_in_with("wrong-password")
      leaver_answer = flash[:alert]

      post user_session_path, params: { user: { email: "nobody@example.com", password: "wrong-password" } }

      assert_equal flash[:alert], leaver_answer
      assert_no_match I18n.t("devise.failure.access_ended"), leaver_answer.to_s
    end

    should "answer a reset request for a leaver as for anyone, and send the email" do
      leave!
      member = create(:user, email: "member@example.com", password: PASSWORD)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: member) }

      assert_emails(1) { perform_enqueued_jobs { post user_password_path, params: { user: { email: @account.email } } } }
      leaver_answer = [ response.status, flash[:notice] ]
      assert_emails(1) { perform_enqueued_jobs { post user_password_path, params: { user: { email: member.email } } } }

      assert_equal [ response.status, flash[:notice] ], leaver_answer
    end

    should "end an open session at its next request" do
      sign_in_with(PASSWORD)
      get root_path
      assert_response :success

      leave!
      get root_path

      assert_redirected_to new_user_session_path
    end

    should "admit the person again once they return" do
      leave!
      ActsAsTenant.with_tenant(@tenant) { @person.update!(status: "active") }

      sign_in_with(PASSWORD)
      get root_path

      assert_response :success
    end

    should "keep a global admin's access" do
      @account.update!(global_admin: true, global_admin_source: "console")
      leave!

      sign_in_with(PASSWORD)
      get root_path

      assert_not_equal new_user_session_path, URI(response.location.to_s).path if response.redirect?
      assert_nil flash[:alert]
    end
  end

  context "an account in two tenants that left one" do
    setup do
      @other = create(:tenant, name: "Workspace B")
      ActsAsTenant.with_tenant(@other) do
        stayer = create(:person, tenant: @other, email: @account.email, status: "active")
        create(:tenant_user, tenant: @other, user: @account, person: stayer)
      end
      leave!
    end

    should "sign in to the tenant it still belongs to" do
      sign_in_with(PASSWORD)

      assert_equal @other.id, session[:current_tenant_id]
      get root_path
      assert_response :success
    end

    should "offer only that tenant" do
      assert_equal [ @other ], ActsAsTenant.without_tenant { @account.tenants.to_a }
      assert_equal [ @other.id, @tenant.id ].sort, ActsAsTenant.without_tenant { @account.tenants_including_left.ids.sort }
    end

    should "get no access in the tenant it left" do
      approval = call_that_outlived_leaving
      sign_in_with(PASSWORD)

      post approve_mcp_approval_path(approval)

      assert_equal ApplicationController::CHOOSE_TENANT_MESSAGE, flash[:alert]
      assert approval.reload.pending?
    end
  end

  context "a person a notification provisioned" do
    should "sign in and reach their tenant" do
      newcomer = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, email: "newcomer@example.com", status: "active")
      end
      account = newcomer.ensure_user!
      account.update!(password: PASSWORD)

      post user_session_path, params: { user: { email: account.email, password: PASSWORD } }
      get root_path

      assert_response :success
      assert_equal @tenant.id, session[:current_tenant_id]
      assert account.admitted_to?(@tenant)
    end
  end

  context "Google sign-in" do
    should "not create an account for a person who has left" do
      newcomer = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, email: "gone@example.com", status: "inactive")
      end

      assert_no_difference -> { User.count } do
        assert_equal [ nil, :no_matching_account ], User.from_google_omniauth(google_auth(newcomer.email))
      end
    end

    should "refuse a linked Google identity once the person has left, and say access has ended" do
      @account.update!(provider: "google_oauth2", uid: "google-uid-leaver")
      leave!
      OmniAuth.config.mock_auth[:google_oauth2] = google_auth(@account.email, uid: "google-uid-leaver")

      post user_google_oauth2_omniauth_authorize_path
      follow_redirect!
      follow_redirect! while response.redirect?

      assert_match I18n.t("devise.failure.access_ended"), response.body
    ensure
      OmniAuth.config.mock_auth[:google_oauth2] = nil
    end
  end

  context "an account with no person whose address names a person who has left" do
    setup do
      @account = create(:user, email: "gone@example.com", password: PASSWORD)
      ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, email: @account.email, status: "inactive")
        @membership = create(:tenant_user, tenant: @tenant, user: @account, person: nil)
      end
    end

    should "refuse a proven password, link no one, and create no other person" do
      assert_no_difference -> { Person.unscoped.count } do
        sign_in_with(PASSWORD)
        get root_path
      end

      assert_redirected_to new_user_session_path
      assert_not @account.admitted_to?(@tenant)

      assert_nil @membership.reload.person_id
      assert_empty Rails.configuration.event_store.read
        .stream(EventStreamNaming.tenant_account_grants_stream(tenant: @tenant))
        .of_type([ AccountGrants::Events::AccountLinkedToPerson ]).to_a
    end
  end

  context "MCP" do
    setup do
      @application = mcp_application
      @token = Mcp::AccessToken.create!(application: @application, resource_owner_id: @account.id,
                                        tenant_id: @tenant.id, scopes: "read write", expires_in: 3600)
    end

    should "refuse a call with a token issued before the person left" do
      leave!

      post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "initialize" }.to_json,
                            headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{@token.token}" }

      assert_response :unauthorized
    end

    should "admit the account to the tenant only while its person has not left" do
      assert @account.admitted_to?(@tenant)
      leave!
      assert_not @account.reload.admitted_to?(@tenant)
    end
  end

  context "an admin impersonating a leaver" do
    setup do
      @admin = create(:user, password: PASSWORD)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @admin, role: :admin) }
      leave!
      post user_session_path, params: { user: { email: @admin.email, password: PASSWORD } }
      post impersonation_path, params: { tenant_user_id: @membership.id }
    end

    should "see their view, read-only" do
      assert_match(/viewing as/i, flash[:notice])

      patch tenant_user_path(@membership), params: { tenant_user: { role: "admin" } }

      assert_match(/read-only/, flash[:alert])
      assert_equal "member", @membership.reload.role
    end

    should "not reach the leaver's held calls" do
      approval = call_that_outlived_leaving

      get mcp_approval_path(approval)

      assert_equal "Not found.", flash[:alert]
    end

    should "authorise no MCP client while impersonating" do
      assert_no_difference -> { Mcp::AccessGrant.count } do
        post oauth_authorization_path, params: { client_id: mcp_application.uid, redirect_uri: "https://client.example/callback",
                                                 response_type: "code", scope: "read" }
      end
      assert_match(/read-only/, flash[:alert])
    end
  end

  private

  def leave!
    ActsAsTenant.with_tenant(@tenant) { @person.update!(status: "inactive") }
  end

  # Leaving rejects a held call, so this one skips the callback, as one from
  # before that did.
  def call_that_outlived_leaving
    @person.update_columns(status: "active")
    application = mcp_application
    approval = as_mcp_call_by(@account, application, tenant: @tenant) do
      Mcp::PendingApproval.create!(user: @account, tenant: @tenant, client_application: application,
                                   operation_class: "Operations::System::Whoami", arguments: {},
                                   expires_at: 1.hour.from_now)
    end
    @person.update_columns(status: "inactive")
    approval
  end

  def sign_in_with(password)
    post user_session_path, params: { user: { email: @account.email, password: } }
  end

  def mcp_application
    Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                             scopes: "read write", confidential: false)
  end

  def google_auth(email, uid: "google-uid-new")
    OmniAuth::AuthHash.new(provider: "google_oauth2", uid:,
                           info: { email:, email_verified: true }, extra: { raw_info: { email_verified: true } })
  end
end
