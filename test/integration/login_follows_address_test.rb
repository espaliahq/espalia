# frozen_string_literal: true

require "test_helper"

class LoginFollowsAddressTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper

  setup do
    @tenant = create(:tenant)
    @account = create(:user, email: "first@example.com", password: "old-password-1", password_confirmation: "old-password-1",
                             provider: "google_oauth2", uid: "google-uid-1")
    @person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "first@example.com") }
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @account, person: @person) }
  end

  context "a person whose address changes" do
    should "take their login to the new address" do
      rename

      assert_equal "renamed@example.com", @account.reload.email
      assert_not @account.address_disputed?
    end

    should "end what the login's old credentials opened" do
      sign_in("first@example.com")
      @account.send_reset_password_instructions
      token = create_mcp_token

      rename

      get root_path
      assert_redirected_to new_user_session_path
      @account.reload
      assert_nil @account.reset_password_token
      assert_nil @account.uid
      assert_nil @account.remember_created_at
      assert token.reload.revoked?
    end

    should "get back in with Google at the new address" do
      rename

      assert_equal [ @account, nil ], User.from_google_omniauth(google_auth("renamed@example.com"))
    end

    should "get back in with a reset sent to the new address, and none to the old" do
      rename

      assert_no_emails { perform_enqueued_jobs { post user_password_path, params: { user: { email: "first@example.com" } } } }
      assert_emails(1) { perform_enqueued_jobs { post user_password_path, params: { user: { email: "renamed@example.com" } } } }
    end

    should "close the login's live connections once the change is committed" do
      closed = nil
      ApplicationCable::Connection.stub(:disconnect, ->(ids) { closed = ids }) { rename }

      assert_equal [ @account.id ], closed
    end

    should "leave the login while another person it is linked to keeps the old address" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        create(:tenant_user, tenant: other, user: @account, person: create(:person, tenant: other, email: "first@example.com"))
      end

      rename

      assert_equal "first@example.com", @account.reload.email
      assert_equal "google-uid-1", @account.uid
    end

    should "take the login once every person it is linked to has the new address" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        create(:tenant_user, tenant: other, user: @account, person: create(:person, tenant: other, email: "renamed@example.com"))
      end

      rename

      assert_equal "renamed@example.com", @account.reload.email
    end

    should "leave the login, and still save the person, when another login holds the new address" do
      create(:user, email: "renamed@example.com")

      rename

      assert_equal "renamed@example.com", @person.reload.email
      assert_equal "first@example.com", @account.reload.email
    end

    should "end what the old address opened when it is left behind" do
      create(:user, email: "renamed@example.com")
      token = create_mcp_token

      rename

      @account.reload
      assert_not @account.valid_password?("old-password-1")
      assert_nil @account.uid
      assert token.reload.revoked?
    end

    should "refuse the change, and leave the login, when the address moved since the person was read" do
      Person.where(id: @person.id).update_all(email: "elsewhere@example.com")

      assert_not ActsAsTenant.with_tenant(@tenant) { @person.update(email: "renamed@example.com") }
      assert_includes @person.errors.details[:email], { error: :changed_meanwhile }
      assert_equal "elsewhere@example.com", @person.reload.email
      assert_equal "first@example.com", @account.reload.email
    end
  end

  context "a login that can't move with its person" do
    setup { @holder = create(:user, email: "renamed@example.com") }

    should "be shown to admins by id, and keep its membership and role" do
      @account.tenant_users.first.update!(role: :admin)

      rename

      row = ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.login_rows.sole }
      assert_equal [ @account.id, @person.id ], [ row.issue.user_id, row.person.id ]
      assert_equal "admin", TenantUser.find_by!(user_id: @account.id).role
      assert_equal @person.id, TenantUser.find_by!(user_id: @account.id).person_id
    end

    should "stay shown in another tenant when its person here gets its address back" do
      other = create(:tenant)
      elsewhere = ActsAsTenant.with_tenant(other) do
        create(:person, tenant: other, email: "first@example.com").tap do
          create(:tenant_user, tenant: other, user: @account, person: it)
        end
      end
      rename
      ActsAsTenant.with_tenant(other) { elsewhere.update!(email: "second@example.com") }

      ActsAsTenant.with_tenant(@tenant) { @person.update!(email: "first@example.com") }

      assert_equal [ other.id ], HrisSyncIssue.unscoped.where(kind: "login_address").pluck(:tenant_id)
    end

    should "be shown only in the tenant whose person changed" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        create(:tenant_user, tenant: other, user: @account, person: create(:person, tenant: other, email: "first@example.com"))
      end

      rename

      assert_equal [ @tenant.id ], HrisSyncIssue.unscoped.where(kind: "login_address").pluck(:tenant_id)
    end

    should "no longer be shown once its address is its person's again" do
      rename
      @holder.destroy!

      ActsAsTenant.with_tenant(@tenant) { @person.update!(email: "first@example.com") }

      assert_empty ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.login_rows }
      assert_empty HrisSyncIssue.unscoped.where(kind: "login_address")
    end

    should "lose its credentials, and be shown, once another person here takes its address" do
      rename
      newcomer = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "first@example.com") }

      @account.reload
      assert_equal "first@example.com", @account.email
      assert_not @account.valid_password?("old-password-1")
      assert_nil @account.uid
      assert_equal @person.id, ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.login_rows.sole.person.id }
      assert_nil newcomer.ensure_user!
    end

    should "close its live connections once another person here takes its address" do
      rename
      closed = nil

      ApplicationCable::Connection.stub(:disconnect, ->(ids) { closed = ids }) do
        ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "first@example.com") }
      end

      assert_equal [ @account.id ], closed
    end
  end

  should "keep the credentials of a login linked elsewhere to the person who holds its address" do
    other = create(:tenant)
    ActsAsTenant.with_tenant(other) do
      create(:tenant_user, tenant: other, user: @account, person: create(:person, tenant: other, email: "first@example.com"))
    end
    TenantUser.where(tenant: @tenant, user: @account).delete_all
    rename

    ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "first@example.com") }

    assert @account.reload.valid_password?("old-password-1")
    assert_empty HrisSyncIssue.unscoped.where(kind: "login_address")
  end

  should "leave the login alone when the person changes but their address doesn't" do
    ActsAsTenant.with_tenant(@tenant) { @person.update!(name: "Renamed Person") }

    assert_equal "google-uid-1", @account.reload.uid
  end

  private

  def rename
    ActsAsTenant.with_tenant(@tenant) { @person.update!(email: "renamed@example.com") }
  end

  def sign_in(email)
    post user_session_path, params: { user: { email:, password: "old-password-1" } }
    get root_path
    assert_response :success
  end

  def create_mcp_token
    client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    Mcp::AccessToken.create!(application: client, resource_owner_id: @account.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end

  def google_auth(email, uid: "google-uid-2")
    OmniAuth::AuthHash.new(provider: "google_oauth2", uid:,
                           info: { email:, email_verified: true }, extra: { raw_info: { email_verified: true } })
  end
end
