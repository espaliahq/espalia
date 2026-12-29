# frozen_string_literal: true

require "test_helper"

# What the login behind a membership tied for good can do here once an admin
# removes that membership: a sign-in alone lets it back in nowhere. The login
# belongs to another tenant too, so it keeps its address and password.
class RemovedTiedAccountSignInTest < ActionDispatch::IntegrationTest
  PASSWORD = "password123"

  setup do
    @tenant = create(:tenant, name: "Workspace A")
    @login = create(:user, email: "moved@example.com", password: PASSWORD, provider: "google_oauth2", uid: "uid-moved")
    create(:tenant_user, tenant: create(:tenant, name: "Workspace B"), user: @login)
    ActsAsTenant.with_tenant(@tenant) do
      gone = create(:person, tenant: @tenant)
      @ended = create(:tenant_user, tenant: @tenant, user: @login, person: nil)
      @ended.link_to!(gone, match: :admin)
      @ended.update_columns(person_id: nil, tied_person_id: gone.id)
      gone.destroy!
      PersonlessMemberships.new(@tenant).remove!(@ended)
    end
  end

  should "find the login by Google and give it no membership here" do
    user, failure = User.from_google_omniauth(google_auth)

    assert_equal @login.id, user.id
    assert_nil failure
    assert_not TenantUser.unscoped.where(tenant: @tenant, user: @login).exists?
  end

  should "find the login by Google address alone and give it no membership here" do
    @login.update_columns(provider: nil, uid: nil)

    user, = User.from_google_omniauth(google_auth)

    assert_equal @login.id, user.id
    assert_not TenantUser.unscoped.where(tenant: @tenant, user: @login).exists?
  end

  should "sign in with a password and reach nothing here" do
    post user_session_path, params: { user: { email: @login.email, password: PASSWORD } }
    follow_redirect! while response.redirect?

    assert_not TenantUser.unscoped.where(tenant: @tenant, user: @login).exists?
    assert_not_equal @tenant.id, session[:current_tenant_id]
  end

  should "come back as a fresh plain member only when someone here the tenant admits carries its address" do
    person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: @login.email) }

    ActsAsTenant.with_tenant(@tenant) { person.ensure_user! }

    fresh = TenantUser.unscoped.find_by!(tenant: @tenant, user: @login)
    assert_equal person.id, fresh.person_id
    assert_predicate fresh, :member?
  end

  should "leave a login that belonged nowhere else unable to sign in with its old password" do
    alone = create(:user, email: "alone@example.com", password: PASSWORD)
    ActsAsTenant.with_tenant(@tenant) do
      PersonlessMemberships.new(@tenant).remove!(create(:tenant_user, tenant: @tenant, user: alone, person: nil))
    end

    post user_session_path, params: { user: { email: "alone@example.com", password: PASSWORD } }

    assert_nil session[:current_tenant_id]
    assert_not User.exists?(email: "alone@example.com")
  end

  private

  def google_auth
    OmniAuth::AuthHash.new(provider: "google_oauth2", uid: "uid-moved",
                           info: { email: @login.email, email_verified: true }, extra: { raw_info: { email_verified: true } })
  end
end
