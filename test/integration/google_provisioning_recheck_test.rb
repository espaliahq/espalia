# frozen_string_literal: true

require "test_helper"

# A Google sign-in that matched a person by address provisions only if that
# person still carries the address and is still admitted once it holds them.
class GoogleProvisioningRecheckTest < ActiveSupport::TestCase
  ADDRESS = "colleague@example.com"

  # Runs a change once, after the lookup and before provisioning.
  module BetweenLookupAndProvisioning
    def provision_from_person!(person, auth)
      change, Thread.current[:between_lookup_and_provisioning] = Thread.current[:between_lookup_and_provisioning], nil
      change&.call(person)
      super
    end
  end
  User.singleton_class.prepend(BetweenLookupAndProvisioning)

  setup do
    @tenant = create(:tenant)
    @person = in_tenant { create(:person, tenant: @tenant, email: ADDRESS) }
  end

  teardown do
    Thread.current[:between_lookup_and_provisioning] = nil
    ActsAsTenant.current_tenant = nil
  end

  should "create nothing when the person's address changes after the lookup" do
    between { @person.update_columns(email: "moved@example.com") }

    assert_equal [ nil, :no_matching_account ], User.from_google_omniauth(google_auth)

    assert_nothing_created
  end

  should "create nothing when the person, linked to another login, changes address after the lookup" do
    other = create(:user, email: "colleague.other@example.com")
    in_tenant { create(:tenant_user, tenant: @tenant, user: other, person: nil).link_to!(@person, match: :sign_in) }
    between { @person.update_columns(email: "moved@example.com") }

    assert_equal [ nil, :no_matching_account ], User.from_google_omniauth(google_auth)

    assert_nothing_created
  end

  should "create nothing when the person leaves after the lookup" do
    between { @person.update_columns(status: "inactive") }

    assert_equal [ nil, :no_matching_account ], User.from_google_omniauth(google_auth)

    assert_nothing_created
  end

  should "provision for another person who took the address after the lookup" do
    newcomer = nil
    between do
      @person.update_columns(email: "moved@example.com")
      newcomer = in_tenant { create(:person, tenant: @tenant, email: ADDRESS) }
    end

    account, = User.from_google_omniauth(google_auth)

    assert_equal newcomer.id, in_tenant { TenantUser.find_by!(user: account) }.person_id
  end

  should "leave no login at the old address linked to a person who moved off it" do
    between { @person.update_columns(email: "moved@example.com") }

    User.from_google_omniauth(google_auth)
    account, = User.from_google_omniauth(google_auth("moved@example.com", uid: "google-uid-2"))

    assert_equal [ "moved@example.com" ], in_tenant { TenantUser.where(person: @person).map { it.user.email } }
    assert_equal "moved@example.com", account.email
  end

  should "provision and link a login for an admitted person at the address" do
    account, reason = User.from_google_omniauth(google_auth)

    assert_nil reason
    assert_equal ADDRESS, account.email
    assert_equal @person.id, in_tenant { TenantUser.find_by!(user: account) }.person_id
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def between(&change) = Thread.current[:between_lookup_and_provisioning] = ->(_) { change.call }

  def assert_nothing_created
    assert_not User.exists?(email: ADDRESS)
    assert_not TenantUser.unscoped.where(tenant_id: @tenant.id).joins(:user).exists?(users: { email: ADDRESS })
  end

  def google_auth(email = ADDRESS, uid: "google-uid-1")
    OmniAuth::AuthHash.new(provider: "google_oauth2", uid:, info: { "email" => email, "email_verified" => true },
                           extra: { raw_info: { "email_verified" => true } })
  end
end
