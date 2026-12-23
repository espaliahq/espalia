# frozen_string_literal: true

require "test_helper"

class ForgettingClosesLoginTest < ActionDispatch::IntegrationTest
  include McpRequestCredentialsHelpers

  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze
  TODAY = Date.new(2033, 11, 13)

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      @leaver = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1", name: "Pat Example")
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.sync_person(@leaver.id, **PROVENANCE, employment_status: "employed")
      handler.sync_person(@leaver.id, **PROVENANCE, employment_status: "left", left_on: "2026-10-01")
      admin = create(:tenant_user, tenant: @tenant, role: :admin)
      @admin = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
    end
    @account = login("colleague@example.com")
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
  end

  context "a login only this tenant holds" do
    setup { member(@tenant, @account, person: @leaver) }

    should "lose its password, sessions, Google link and reset token" do
      @account.update!(provider: "google_oauth2", uid: "google-uid-1")
      reset_token = @account.send_reset_password_instructions
      sign_in("colleague@example.com")
      get root_path
      assert_response :success

      forget_due

      @account.reload
      assert_not @account.valid_password?("old-password-1")
      assert_nil @account.provider
      assert_nil @account.uid
      assert_nil @account.reset_password_token
      assert_nil User.with_reset_password_token(reset_token)
      get root_path
      assert_redirected_to new_user_session_path
    end

    should "clear its address, so the leaver's address finds nothing" do
      forget_due

      assert_match(/\A[0-9a-f-]{36}@forgotten\.invalid\z/, @account.reload.email)
      assert_not User.exists?(email: "colleague@example.com")
      assert_equal [ nil, :no_matching_account ], User.from_google_omniauth(google_auth("colleague@example.com"))
    end

    should "give a rehire with the same address a fresh account" do
      forget_due
      rehire = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "colleague@example.com") }

      account = rehire.ensure_user!

      assert_not_equal @account.id, account.id
      assert_equal "colleague@example.com", account.email
    end

    should "lose its remember-me cookie" do
      @account.update!(remember_created_at: Time.current)
      sign_in("colleague@example.com", remember: true)
      drop_session_cookie

      forget_due

      get root_path
      assert_redirected_to new_user_session_path
    end

    should "lose its MCP tokens, grants and calls awaiting approval" do
      credentials = mcp_credentials(@account, @tenant)

      forget_due

      assert_equal [ false, false, false ], live_states(credentials)
      call_mcp(credentials.first)
      assert_response :unauthorized
    end
  end

  context "a login still a member of another tenant" do
    setup do
      @other = create(:tenant)
      member(@other, @account)
      member(@tenant, @account, person: @leaver)
    end

    should "still be admitted to the other tenant" do
      sign_in("colleague@example.com")

      forget_due

      get root_path
      assert_response :success
      assert_equal @other.id, session[:current_tenant_id]
    end

    should "keep its password and session and lose only this tenant's MCP access" do
      here = mcp_credentials(@account, @tenant)
      there = mcp_credentials(@account, @other)
      sign_in("colleague@example.com")

      forget_due

      assert @account.reload.valid_password?("old-password-1")
      assert_equal "colleague@example.com", @account.email
      assert_equal [ false, false, false ], live_states(here)
      assert_equal [ true, true, true ], live_states(there)
      call_mcp(here.first)
      assert_response :unauthorized
      call_mcp(there.first)
      assert_response :success
    end

    should "refuse a grant, refresh or approval for this tenant from credentials issued before the forget" do
      token, = mcp_credentials(@account, @tenant)
      salt = @account.authenticatable_salt

      forget_due

      assert_raises(Mcp::RequestCredentials::Replaced) { Mcp::RequestCredentials.set(session_salt: salt) { grant_for(@tenant) } }
      assert_raises(Doorkeeper::Errors::InvalidGrantReuse) { refresh(token) }
      assert_raises(Mcp::RequestCredentials::Replaced) { as_mcp_call_with(token) { approval_for(@tenant) } }
      assert Mcp::RequestCredentials.set(session_salt: salt) { grant_for(@other) }.persisted?
    end

    should "give a rehire's relinked login no MCP access from before the forget" do
      before = mcp_credentials(@account, @tenant)
      salt = @account.authenticatable_salt
      forget_due
      rehire = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "colleague@example.com") }

      assert_equal @account.id, rehire.ensure_user!.id
      assert_empty live_mcp_rows(@tenant)
      assert_equal [ false, false, false ], live_states(before)
      call_mcp(before.first)
      assert_response :unauthorized
      assert_raises(Doorkeeper::Errors::InvalidGrantReuse) { refresh(before.first) }
      assert Mcp::RequestCredentials.set(session_salt: salt) { grant_for(@tenant) }.persisted?, "the rehire may consent again"
    end
  end

  should "clear a login whose only other membership was forgotten" do
    other = create(:tenant)
    elsewhere = member(other, @account)
    member(@tenant, @account, person: @leaver)
    TenantUser.unscoped.where(id: elsewhere.id).update_all(forgotten_at: Time.current, user_id: nil)

    forget_due

    assert_match(/@forgotten\.invalid\z/, @account.reload.email)
  end

  should "keep the password of a login whose person has left another tenant, so it can return there" do
    other = create(:tenant)
    gone = ActsAsTenant.with_tenant(other) { create(:person, tenant: other, email: "colleague@example.com", status: "inactive") }
    member(other, @account, person: gone)
    member(@tenant, @account, person: @leaver)

    forget_due

    assert @account.reload.valid_password?("old-password-1")
    assert_equal "colleague@example.com", @account.email
  end

  # A forgotten membership leaves the login for good, and so does a tie to
  # someone forgotten or gone: those are the tenant_users states the forget's
  # PersonlessMemberships#member_elsewhere? must honour. A left person bars
  # entry too, but only until they return, so member_elsewhere? counts those
  # memberships. A new column that could bar
  # entry for good must be checked there too.
  should "find no tenant_users state but forgotten_at that bars entry" do
    assert_equal({ "forgotten_at" => nil }, TenantUser.where(nil).where_values_hash)
    assert_equal %w[created_at forgotten_at id org_graph_editor person_id role slack_user_id
                    team_planner tenant_id tied_person_id updated_at user_id], TenantUser.column_names.sort
  end

  context "a login whose other membership is tied to someone" do
    setup do
      @other = create(:tenant)
      @tied_to = ActsAsTenant.with_tenant(@other) { create(:person, tenant: @other, email: "colleague@example.com") }
      elsewhere = member(@other, @account, person: nil)
      elsewhere.update_columns(tied_person_id: @tied_to.id)
      member(@tenant, @account, person: @leaver)
    end

    should "keep its password while that person has only left" do
      @tied_to.update_columns(status: "inactive")

      forget_due

      assert @account.reload.valid_password?("old-password-1")
    end

    should "lose its password once that person is forgotten" do
      @tied_to.update_columns(name: Person::FORMER_MEMBER, email: nil, status: "inactive", forgotten_at: Time.current)

      forget_due

      assert_not @account.reload.valid_password?("old-password-1")
    end

    should "lose its password once that person's row is gone" do
      TenantUser.unscoped.where(tied_person_id: @tied_to.id).update_all(tied_person_id: SecureRandom.uuid_v7)

      forget_due

      assert_not @account.reload.valid_password?("old-password-1")
    end
  end

  should "keep a global admin's password and end only this tenant's MCP access" do
    @account.update!(global_admin: true, global_admin_source: "admin_task")
    member(@tenant, @account, person: @leaver)
    credentials = mcp_credentials(@account, @tenant)

    forget_due

    assert @account.reload.valid_password?("old-password-1")
    assert_equal "colleague@example.com", @account.email
    assert_equal [ false, false, false ], live_states(credentials)
  end

  should "close each of a person's logins by its own rule" do
    elsewhere = login("elsewhere@example.com")
    member(create(:tenant), elsewhere)
    member(@tenant, elsewhere, person: @leaver)
    member(@tenant, @account, person: @leaver)
    kept = mcp_credentials(elsewhere, @tenant)
    replaced = mcp_credentials(@account, @tenant)

    forget_due

    assert elsewhere.reload.valid_password?("old-password-1")
    assert_equal "elsewhere@example.com", elsewhere.email
    assert_not @account.reload.valid_password?("old-password-1")
    assert_not_equal "colleague@example.com", @account.email
    assert_equal [ false, false, false ], live_states(kept)
    assert_equal [ false, false, false ], live_states(replaced)
  end

  should "leave the credentials and MCP access of the only admin's login untouched" do
    ActsAsTenant.with_tenant(@tenant) { TenantUser.where(role: "admin").update_all(role: "member") }
    member(@tenant, @account, person: @leaver, role: :admin)
    credentials = mcp_credentials(@account, @tenant)

    report = forget_due

    assert_equal 1, report.held_back
    assert @account.reload.valid_password?("old-password-1")
    assert_equal "colleague@example.com", @account.email
    assert_equal [ true, true, true ], live_states(credentials)
  end

  should "roll the erase back when the grants lock unlinks a login it had not locked" do
    member(@tenant, @account, person: @leaver)
    credentials = mcp_credentials(@account, @tenant)
    forgetting = OrgGraph::Forgetting.new(@tenant, hris: nil)
    forgetting.define_singleton_method(:lock_logins) { |*| [] }

    refusal = assert_raises(OrgGraph::Forgetting::Refused) do
      forgetting.forget(@leaver.id, requested_by: @admin, on: TODAY)
    end

    assert_instance_of OrgGraph::Forgetting::AccountsChanged, refusal
    assert_match(/run it again/, refusal.message)

    assert_not @leaver.reload.forgotten?
    assert @account.reload.valid_password?("old-password-1")
    assert_equal "colleague@example.com", @account.email
    assert_equal [ true, true, true ], live_states(credentials)
  end

  context "a login with no person tied to the leaver" do
    setup do
      @tied = login("moved@example.com")
      @tied_membership = member(@tenant, @tied, person: nil, slack_user_id: "U-TIED")
      @tied_membership.update_columns(tied_person_id: @leaver.id)
    end

    should "end with the forgetting and lose its password when it belongs nowhere else" do
      forget_due

      assert @leaver.reload.forgotten?
      assert_equal [ nil, nil ], tied_row(@tied_membership).values_at(:user_id, :slack_user_id)
      assert tied_row(@tied_membership).forgotten_at
      assert_not @tied.reload.valid_password?("old-password-1")
    end

    should "end with the forgetting and keep its password when it is a member elsewhere" do
      other = create(:tenant)
      member(other, @tied, person: nil)

      forget_due

      assert tied_row(@tied_membership).forgotten_at
      assert @tied.reload.valid_password?("old-password-1")
    end

    should "end nothing when the forget is held back" do
      ActsAsTenant.with_tenant(@tenant) { TenantUser.where(role: "admin").update_all(role: "member") }
      member(@tenant, @account, person: @leaver, role: :admin)

      assert_equal 1, forget_due.held_back

      assert_equal [ @tied.id, @leaver.id, nil ], tied_row(@tied_membership).values_at(:user_id, :tied_person_id, :forgotten_at)
      assert @tied.reload.valid_password?("old-password-1")
    end

    should "roll the erase back when it appears after the locks were taken" do
      forgetting = OrgGraph::Forgetting.new(@tenant, hris: nil)
      forgetting.define_singleton_method(:lock_logins) { |*| [] }

      refusal = assert_raises(OrgGraph::Forgetting::Refused) do
        forgetting.forget(@leaver.id, requested_by: @admin, on: TODAY)
      end

      assert_instance_of OrgGraph::Forgetting::AccountsChanged, refusal
      assert_not @leaver.reload.forgotten?
      assert_equal [ @tied.id, nil ], tied_row(@tied_membership).values_at(:user_id, :forgotten_at)
      assert @tied.reload.valid_password?("old-password-1")
    end

    should "be left alone when someone else is forgotten" do
      @tied_membership.update_columns(tied_person_id: create(:person, tenant: @tenant, status: "inactive").id)
      member(@tenant, @account, person: @leaver)

      forget_due

      assert @leaver.reload.forgotten?
      assert_equal @tied.id, tied_row(@tied_membership).user_id
      assert_nil tied_row(@tied_membership).forgotten_at
    end
  end

  context "a login with no person whose address is the leaver's" do
    setup do
      @leaver.update_columns(status: "inactive")
      @stray = login(@leaver.email)
      @stray_membership = member(@tenant, @stray, person: nil)
    end

    should "end with the forgetting, so the erased address can't admit it again" do
      @leaver.update_columns(status: "active")
      credentials = mcp_credentials(@stray, @tenant)
      @leaver.update_columns(status: "inactive")
      assert_not @stray.admitted_to?(@tenant)

      forget_due

      assert @leaver.reload.forgotten?
      assert_not TenantUser.unscoped.find(@stray_membership.id).user_id
      assert_not @stray.reload.admitted_to?(@tenant)
      assert_match(/@forgotten\.invalid\z/, @stray.email)
      assert_equal [ false, false, false ], live_states(credentials)
    end

    should "record that the tenant has no admin when it was the only one, and forget all the same" do
      @stray_membership.update_columns(role: "admin")
      @admin.tenant_user.update_columns(role: "member")

      forget_due

      assert @leaver.reload.forgotten?
      assert ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.exists?(kind: "no_admin") }
    end

    should "take the cut-over key, the settings, the structure, then the tenant's row, before the person" do
      locks = locks_taken { forget_due }

      assert_equal [ "N", "tenant-T/TenantSettings", "tenant-T/OrgStructure", "tenants FOR SHARE", "tenant-T/Person-P" ], locks.first(5)
    end

    should "take the grants lock a second time for it, and no other lock beyond the forget's own" do
      grants = "tenant-T/AccountGrants"
      person = "tenant-T/Person-P"

      locks = locks_taken { forget_due }

      assert_equal [ "N", "tenant-T/TenantSettings", "tenant-T/OrgStructure", "tenants FOR SHARE", person,
                     "people FOR UPDATE", "users FOR NO KEY UPDATE", person, "plan-keys", grants,
                     "tenant_users FOR SHARE", grants, "users FOR NO KEY UPDATE", "users FOR NO KEY UPDATE" ], locks
    end

    should "roll the erase back when such a login appears after the locks were taken" do
      forgetting = OrgGraph::Forgetting.new(@tenant, hris: nil)
      forgetting.define_singleton_method(:lock_logins) { |*| [] }

      refusal = assert_raises(OrgGraph::Forgetting::Refused) do
        forgetting.forget(@leaver.id, requested_by: @admin, on: TODAY)
      end

      assert_instance_of OrgGraph::Forgetting::AccountsChanged, refusal
      assert_not @leaver.reload.forgotten?
      assert_equal @stray.id, TenantUser.unscoped.find(@stray_membership.id).user_id
      assert @stray.reload.valid_password?("old-password-1")
    end
  end

  context "a membership the grants stream alone links to the leaver" do
    setup do
      @membership = member(@tenant, @account, person: nil)
      ActsAsTenant.with_tenant(@tenant) do
        AccountGrants::Repository.new.with_grants do |grants|
          grants.link_account(tenant_user_id: @membership.id, person_id: @leaver.id, effective_on: Date.current, match: "admin")
        end
      end
      @membership.update_columns(person_id: nil)
    end

    should "be ended with the forget, rather than holding it back" do
      forget_due

      assert @leaver.reload.forgotten?
      assert_not_nil @membership.reload.forgotten_at
    end
  end

  private

  # Each lock taken, in order: an advisory lock by its key, with the tenant
  # and person ids replaced, or a row lock by its table and strength.
  def locks_taken(&)
    locks = []
    counter = lambda do |*, payload|
      sql = payload[:sql]
      next if sql.include?("unlock")

      if sql.include?("pg_advisory")
        key = sql[/hashtextextended\('([^']*)'/, 1] || "N"
        locks << (key.start_with?("plan-keys/") ? "plan-keys" : key.sub(@tenant.id, "T").sub(@leaver.id, "P"))
      elsif (strength = sql[/FOR (NO KEY |KEY )?(UPDATE|SHARE)/])
        locks << "#{sql[/FROM "(\w+)"/, 1]} #{strength}"
      end
    end
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &)
    locks
  end

  def tied_row(membership) = TenantUser.unscoped.find(membership.id)

  def login(email)
    create(:user, email:, password: "old-password-1", password_confirmation: "old-password-1")
  end

  def member(tenant, account, **attributes)
    ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, user: account, **attributes) }
  end

  def forget_due = OrgGraph::Forgetting.new(@tenant, hris: nil).forget_due(on: TODAY)

  def sign_in(email, remember: false)
    post user_session_path, params: { user: { email:, password: "old-password-1", remember_me: remember ? "1" : "0" } }
  end

  def drop_session_cookie
    cookies.delete(Rails.application.config.session_options[:key])
  end

  def live_states(credentials)
    token, grant, approval = credentials.map(&:reload)
    [ !token.revoked?, !grant.revoked?, approval.pending? ]
  end

  def mcp_credentials(account, tenant)
    token = Mcp::AccessToken.create!(application: @client, resource_owner_id: account.id, tenant_id: tenant.id, scopes: "read", expires_in: 3600, use_refresh_token: true)
    grant = as_consent_by(account) do
      Mcp::AccessGrant.create!(application: @client, resource_owner_id: account.id, tenant_id: tenant.id, scopes: "read",
                               expires_in: 600, redirect_uri: @client.redirect_uri)
    end
    approval = as_mcp_call_with(token) do
      Mcp::PendingApproval.create!(user: account, tenant:, client_application: @client,
                                   operation_class: "Operations::System::Whoami", arguments: {}, expires_at: 1.hour.from_now)
    end
    [ token, grant, approval ]
  end

  def grant_for(tenant)
    Mcp::AccessGrant.create!(application: @client, resource_owner_id: @account.id, tenant_id: tenant.id, scopes: "read",
                             expires_in: 600, redirect_uri: @client.redirect_uri)
  end

  def approval_for(tenant)
    Mcp::PendingApproval.create!(user: @account, tenant:, client_application: @client,
                                 operation_class: "Operations::System::Whoami", arguments: {}, expires_at: 1.hour.from_now)
  end

  # The insert a Doorkeeper refresh makes.
  def refresh(issued)
    Mcp::AccessToken.create!(application: @client, resource_owner_id: issued.resource_owner_id, tenant_id: issued.tenant_id,
                             scopes: "read", expires_in: 3600, previous_refresh_token: issued.refresh_token)
  end

  def live_mcp_rows(tenant)
    live = ->(model) { model.where(resource_owner_id: @account.id, tenant_id: tenant.id).where("revoked_at IS NULL OR revoked_at > ?", Time.current) }
    live.(Mcp::AccessToken).to_a + live.(Mcp::AccessGrant).to_a +
      ActsAsTenant.without_tenant { Mcp::PendingApproval.pending.where(user_id: @account.id, tenant_id: tenant.id).to_a }
  end

  def google_auth(email)
    OmniAuth::AuthHash.new(provider: "google_oauth2", uid: "google-uid-2",
                           info: { email:, email_verified: true }, extra: { raw_info: { email_verified: true } })
  end

  def call_mcp(token)
    post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "initialize" }.to_json,
                          headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
  end
end
