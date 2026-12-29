# frozen_string_literal: true

require "test_helper"

class AccountAddressTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @tenant = create(:tenant)
    @account = create(:user, email: "first@example.com", password: "old-password-1", password_confirmation: "old-password-1")
    ActsAsTenant.with_tenant(@tenant) do
      @first = create(:person, tenant: @tenant, email: "first@example.com")
      create(:tenant_user, tenant: @tenant, user: @account, person: @first)
    end
  end

  context "a login whose person now has another address" do
    setup { @first.update_columns(email: "renamed@example.com") }

    should "still sign in by password and stay signed in" do
      sign_in("first@example.com")
      get root_path

      assert_response :success
    end

    should "send no reset for its address, and answer as for any other address" do
      assert_no_emails { perform_enqueued_jobs { post user_password_path, params: { user: { email: "first@example.com" } } } }

      assert_redirected_to new_user_session_path
      assert_match(/If your email address exists/, flash[:notice])
    end

    should "refuse a reset link sent before the change" do
      @first.update_columns(email: "first@example.com")
      token = @account.send_reset_password_instructions
      @first.update_columns(email: "renamed@example.com")

      put user_password_path, params: { user: { reset_password_token: token, password: "new-password-1", password_confirmation: "new-password-1" } }

      assert_match "Please contact your administrator", response.body
      assert @account.reload.valid_password?("old-password-1")
    end

    should "refuse a Google sign-in by its address" do
      assert_equal [ nil, :account_needs_attention ], User.from_google_omniauth(google_auth("first@example.com"))
      assert_nil @account.reload.uid
    end

    should "still sign in by its own Google identity" do
      @account.update!(provider: "google_oauth2", uid: "google-uid-1")

      assert_equal [ @account, nil ], User.from_google_omniauth(google_auth("first@example.com", uid: "google-uid-1"))
    end

    should "not be given to the person who now holds its address" do
      second = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "first@example.com") }

      assert_no_difference -> { User.count } do
        assert_nil second.ensure_user!
      end
      assert_nil second.reload.user
    end

    should "not be adopted into another tenant by its address" do
      other = create(:tenant)
      newcomer = ActsAsTenant.with_tenant(other) { create(:person, tenant: other, email: "first@example.com") }

      assert_nil newcomer.ensure_user!
      assert_not @account.reload.admitted_to?(other)
    end
  end

  context "a login whose address another person in its tenant now holds" do
    setup do
      @first.update_columns(email: "renamed@example.com")
      @second = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "first@example.com") }
    end

    should "be signed out of a session opened before, with a message that names no one" do
      @second.update_columns(email: "second@example.com")
      @first.update_columns(email: "first@example.com")
      @account.update!(password: "old-password-1", password_confirmation: "old-password-1")
      sign_in("first@example.com")
      get root_path
      assert_response :success
      @first.update_columns(email: "renamed@example.com")
      @second.update_columns(email: "first@example.com")

      get root_path

      assert_redirected_to new_user_session_path
      follow_redirect!
      assert_includes response.body, "sign you in right now. Please contact your administrator."
    end

    should "be refused a session by its own Google identity, with a message that names no one" do
      @account.update!(provider: "google_oauth2", uid: "google-uid-1")
      Rails.application.env_config["devise.mapping"] = Devise.mappings[:user]
      OmniAuth.config.mock_auth[:google_oauth2] = google_auth("first@example.com", uid: "google-uid-1")
      Rails.application.env_config["omniauth.auth"] = OmniAuth.config.mock_auth[:google_oauth2]

      get user_google_oauth2_omniauth_callback_path
      follow_redirect! while response.redirect?

      assert_includes response.body, "sign you in right now. Please contact your administrator."
      get root_path
      assert_redirected_to new_user_session_path
    ensure
      Rails.application.env_config.except!("omniauth.auth", "devise.mapping")
      OmniAuth.config.mock_auth[:google_oauth2] = nil
    end

    should "count a person holding its address in other case" do
      @second.update_columns(email: "First@Example.com")

      assert @account.reload.address_held_by_another?
    end

    should "give nothing to the person it is still linked to" do
      assert_nil @first.reload.ensure_user!
    end

    should "be refused a password sign-in" do
      sign_in("first@example.com")
      get root_path

      assert_redirected_to new_user_session_path
    end

    should "still be given to a person in another tenant where its address is its own" do
      other = create(:tenant)
      elsewhere = ActsAsTenant.with_tenant(other) do
        create(:person, tenant: other, email: "first@example.com").tap do
          create(:tenant_user, tenant: other, user: @account, person: it)
        end
      end

      assert_equal @account, elsewhere.reload.ensure_user!
    end

    should "be refused MCP calls" do
      client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
      token = Mcp::AccessToken.create!(application: client, resource_owner_id: @account.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)

      post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "initialize" }.to_json,
                            headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }

      assert_response :unauthorized
      assert_equal "token error: account_needs_attention", response.parsed_body.dig("error", "message")
    end

    should "still answer MCP calls in another tenant where its address is its own person's" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        create(:tenant_user, tenant: other, user: @account, person: create(:person, tenant: other, email: "first@example.com"))
      end
      client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
      token = Mcp::AccessToken.create!(application: client, resource_owner_id: @account.id, tenant_id: other.id, scopes: "read", expires_in: 3600)

      post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "initialize" }.to_json,
                            headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }

      assert_response :success
    end
  end

  should "give nothing for a person whose address, in any case, is an account linked here to someone else" do
    @first.update_columns(email: "renamed@example.com")
    newcomer = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "First@example.com") }

    assert_nil newcomer.ensure_user!
    assert_equal @first, @account.tenant_users.first.person
  end

  should "answer again once its own address changes" do
    other = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "elsewhere@example.com") }
    assert_not @account.address_held_by_another?

    @account.email = other.email

    assert @account.address_held_by_another?
  end

  should "leave a login alone while its address is its own person's" do
    assert_not @account.address_disputed?
    sign_in("first@example.com")
    get root_path

    assert_response :success
  end

  private

  def sign_in(email)
    post user_session_path, params: { user: { email:, password: "old-password-1" } }
  end

  def google_auth(email, uid: "google-uid-2")
    OmniAuth::AuthHash.new(provider: "google_oauth2", uid:,
                           info: { email:, email_verified: true }, extra: { raw_info: { email_verified: true } })
  end
end
