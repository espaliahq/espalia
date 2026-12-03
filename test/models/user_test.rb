# frozen_string_literal: true

require "test_helper"

class UserTest < ActiveSupport::TestCase
  subject { build(:user) }

  context "associations" do
    should have_many(:tenant_users).dependent(:destroy)
    should have_many(:tenants).through(:admitted_tenant_users)
    should have_many(:tenants_including_left).through(:tenant_users)
  end

  context "notification preferences" do
    should "default to an empty hash" do
      assert_equal({}, build(:user).notification_preferences)
    end

    should "resolve #notifies_via? from registry defaults when unset" do
      user = build(:user)
      assert user.notifies_via?(:evidence_requested, :slack)
      assert_not user.notifies_via?(:evidence_request_responded, :slack)
    end

    should "persist and honour overrides via #update_notification_preference" do
      user = create(:user)
      assert user.update_notification_preference(:evidence_requested, slack: false, in_app: true)

      user.reload
      assert_not user.notifies_via?(:evidence_requested, :slack)
      assert user.notifies_via?(:evidence_requested, :in_app)
    end

    should "ignore unknown channels and reject unknown types" do
      user = create(:user)
      assert user.update_notification_preference(:evidence_requested, sms: true, slack: false)
      assert_not user.notification_preferences["evidence_requested"].key?("sms")

      assert_not user.update_notification_preference(:nonexistent_type, slack: true)
    end

    should "preserve an existing channel override when another channel is updated" do
      user = create(:user)
      user.update_notification_preference(:evidence_requested, email: false)
      user.update_notification_preference(:evidence_requested, slack: false) # settings UI omits email

      user.reload
      assert_not user.notifies_via?(:evidence_requested, :email), "email override must survive a slack-only update"
      assert_not user.notifies_via?(:evidence_requested, :slack)
    end
  end

  context "validations" do
    should validate_presence_of(:email)
    should validate_uniqueness_of(:email).case_insensitive
  end

  context "color scheme" do
    should "default to auto" do
      assert_equal "auto", build(:user).color_scheme
    end

    should "accept light and dark and reject anything else" do
      user = build(:user)
      %w[auto light dark].each do |scheme|
        user.color_scheme = scheme
        assert user.valid?, "#{scheme} should be valid"
      end

      user.color_scheme = "sepia"
      assert_not user.valid?
      assert user.errors.added?(:color_scheme, :inclusion, value: "sepia")
    end

    should "give data_scheme only for an explicit choice" do
      assert_nil build(:user, color_scheme: :auto).data_scheme
      assert_equal "light", build(:user, color_scheme: :light).data_scheme
      assert_equal "dark", build(:user, color_scheme: :dark).data_scheme
    end
  end

  context "global_admin?" do
    should "return false by default" do
      assert_not subject.global_admin?
    end

    should "return true when global_admin is set" do
      user = build(:user, global_admin: true)
      assert user.global_admin?
    end
  end

  def build_auth(email:, uid: "google-uid-1", verified: true)
    OmniAuth::AuthHash.new(
      provider: "google_oauth2",
      uid: uid,
      info: { "email" => email, "email_verified" => verified, "name" => "Test User" },
      extra: { raw_info: { "email_verified" => verified } }
    )
  end

  context ".from_google_omniauth" do
    should "refuse when the Google email is not verified" do
      user, reason = User.from_google_omniauth(build_auth(email: "x@example.com", verified: false))
      assert_nil user
      assert_equal :email_unverified, reason
    end

    should "refuse with :invalid_payload when the auth hash is missing fields" do
      _, reason = User.from_google_omniauth(OmniAuth::AuthHash.new(provider: "google_oauth2"))
      assert_equal :invalid_payload, reason
    end

    should "return the existing User and backfill provider/uid when matched by email" do
      user = create(:user, email: "alice@example.com")
      assert_nil user.provider

      result, reason = User.from_google_omniauth(build_auth(email: "Alice@example.com", uid: "uid-42"))

      assert_nil reason
      assert_equal user.id, result.id
      result.reload
      assert_equal "google_oauth2", result.provider
      assert_equal "uid-42", result.uid
    end

    should "find the existing User for a mixed-case, padded address, creating none" do
      user = create(:user, email: "alice@example.com")

      result, reason = assert_no_difference(-> { User.count }) do
        User.from_google_omniauth(build_auth(email: "  Alice@Example.COM ", uid: "uid-42"))
      end

      assert_nil reason
      assert_equal user.id, result.id
    end

    should "provision from a Person for a mixed-case, padded address" do
      tenant = create(:tenant)
      person = ActsAsTenant.with_tenant(tenant) { create(:person, tenant:, email: "dana@example.com") }

      result, reason = User.from_google_omniauth(build_auth(email: "  Dana@Example.COM ", uid: "uid-9"))

      assert_nil reason
      assert_equal "dana@example.com", result.email
      assert_equal person.id, TenantUser.unscoped.find_by!(user_id: result.id).person_id
    end

    should "return the existing User unchanged when matched by provider+uid" do
      user = create(:user, email: "bob@example.com", provider: "google_oauth2", uid: "uid-7")
      result, reason = User.from_google_omniauth(build_auth(email: "bob+changed@example.com", uid: "uid-7"))

      assert_nil reason
      assert_equal user.id, result.id
    end

    should "auto-create User and TenantUser when only a Person matches" do
      tenant = create(:tenant)
      person = ActsAsTenant.with_tenant(tenant) do
        create(:person, tenant: tenant, email: "carol@example.com")
      end

      assert_difference -> { User.count } => 1, -> { TenantUser.count } => 1 do
        result, reason = User.from_google_omniauth(build_auth(email: "Carol@example.com", uid: "uid-9"))
        assert_nil reason
        assert_equal "carol@example.com", result.email
        assert_equal "google_oauth2", result.provider
      end

      tenant_user = TenantUser.where(tenant: tenant).order(:created_at).last
      assert_equal person.id, tenant_user.person_id
      assert_equal "member", tenant_user.role
      roles = ActsAsTenant.with_tenant(tenant) { AccountGrants::Repository.new.reading_locked(&:roles) }
      assert_equal({ tenant_user.id => "member" }, roles)
    end

    should "create the account unlinked when another account holds the matching Person" do
      tenant = create(:tenant)
      person, holder = ActsAsTenant.with_tenant(tenant) do
        held = create(:person, tenant: tenant, email: "erin@example.com")
        [ held, create(:tenant_user, tenant: tenant, person: nil).tap { it.link_to!(held, match: :admin) } ]
      end

      result, reason = User.from_google_omniauth(build_auth(email: "erin@example.com", uid: "uid-11"))

      assert_nil reason
      account = TenantUser.find_by!(user_id: result.id)
      assert_nil account.person_id
      assert_equal person.id, holder.reload.person_id
      roles = ActsAsTenant.with_tenant(tenant) { AccountGrants::Repository.new.reading_locked(&:roles) }
      assert_equal "member", roles[account.id]
    end

    context "when the grants stream records a matching person as forgotten" do
      setup do
        @stream_forgotten = lambda do |tenant|
          ActsAsTenant.with_tenant(tenant) do
            person = create(:person, tenant:, email: "gale@example.com")
            create(:tenant_user, tenant:, person: nil).link_to!(person, match: :admin)
            AccountGrants::CommandHandler.new.unlink_forgotten(person.id)
            person
          end
        end
      end

      should "refuse with :no_matching_account, leaving no account, when the row still holds the email" do
        tenant = create(:tenant)
        @stream_forgotten.(tenant)

        assert_no_difference -> { User.count } do
          assert_equal [ nil, :no_matching_account ], User.from_google_omniauth(build_auth(email: "gale@example.com", uid: "uid-g"))
        end
        assert_equal 1, TenantUser.unscoped.where(tenant_id: tenant.id).count
      end

      should "provision the first live match after two forgotten ones" do
        tenants = Array.new(3) { create(:tenant) }
        travel_to(2.days.ago) { @stream_forgotten.(tenants[0]) }
        travel_to(1.day.ago) { @stream_forgotten.(tenants[1]) }
        live = ActsAsTenant.with_tenant(tenants[2]) { create(:person, tenant: tenants[2], email: "gale@example.com") }

        user, reason = User.from_google_omniauth(build_auth(email: "gale@example.com", uid: "uid-g"))

        assert_nil reason
        assert_equal [ tenants[2].id ], TenantUser.unscoped.where(user_id: user.id).pluck(:tenant_id)
        assert_equal live.id, TenantUser.unscoped.find_by!(user_id: user.id).person_id
      end
    end

    should "refuse with :no_matching_account when no User and no Person matches" do
      user, reason = User.from_google_omniauth(build_auth(email: "stranger@example.com", uid: "uid-x"))
      assert_nil user
      assert_equal :no_matching_account, reason
    end

    should "recover by re-linking when a concurrent sign-in already created the User" do
      tenant = create(:tenant)
      ActsAsTenant.with_tenant(tenant) do
        create(:person, tenant: tenant, email: "dana@example.com")
      end

      # Simulate the race: provision_from_person! raises RecordNotUnique
      # because another request created the User mid-flight. The winning
      # User is created INSIDE the stub so the first lookups in
      # from_google_omniauth miss and the rescue branch is exercised.
      existing = nil
      called = false
      result = reason = nil
      User.stub(:provision_from_person!, lambda { |*|
        called = true
        existing = create(:user, email: "dana@example.com", provider: "google_oauth2", uid: "uid-race")
        raise ActiveRecord::RecordNotUnique
      }) do
        result, reason = User.from_google_omniauth(build_auth(email: "dana@example.com", uid: "uid-race"))
      end

      assert called, "expected provision_from_person! to be invoked"
      assert_nil reason
      assert_equal existing.id, result.id
    end
  end

  should "set a password through reset_password when no reset link is pending" do
    user = create(:user)

    assert user.reset_password("new-password-1", "new-password-1")
    assert user.reload.valid_password?("new-password-1")
  end

  context "#admitted_to?" do
    setup do
      @account = create(:user)
      @tenant = create(:tenant)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @account) }
    end

    should "answer for a tenant given as a record or an id" do
      assert @account.admitted_to?(@tenant)
      assert @account.admitted_to?(@tenant.id)
    end

    should "answer false for no tenant, or one the account is not a member of" do
      assert_not @account.admitted_to?(nil)
      assert_not @account.admitted_to?(create(:tenant))
    end
  end

  context "tenants, loaded through a preload or a join" do
    setup do
      @account = create(:user)
      @stayed, @left = create(:tenant), create(:tenant)
      { @stayed => "active", @left => "inactive" }.each do |tenant, status|
        ActsAsTenant.with_tenant(tenant) do
          person = create(:person, tenant:, email: @account.email, status:)
          create(:tenant_user, tenant:, user: @account, person:)
        end
      end
    end

    should "hold only the tenants that still admit the account" do
      ActsAsTenant.without_tenant do
        assert_equal [ @stayed.id ], User.includes(:tenants).find(@account.id).tenants.map(&:id)
        assert_equal [ @stayed.id ], User.eager_load(:tenants).find(@account.id).tenants.map(&:id)
        assert_equal [ @stayed.id ], User.joins(:tenants).where(id: @account.id).pluck("tenants.id")
      end
    end
  end

  context "#access_ended?" do
    setup do
      @account = create(:user)
      @tenant = create(:tenant)
      ActsAsTenant.with_tenant(@tenant) do
        @person = create(:person, tenant: @tenant, email: @account.email, status: "active")
        create(:tenant_user, tenant: @tenant, user: @account, person: @person)
      end
    end

    should "cost one query, asked on every request, and none when asked again" do
      assert_queries_count(1) { assert_not @account.access_ended? }
      assert_no_queries { @account.access_ended? }
    end

    should "be true once every tenant has recorded the person as left" do
      @person.update_column(:status, "inactive")

      assert @account.reload.access_ended?
      assert_equal :access_ended, @account.inactive_message
      assert_not @account.active_for_authentication?
    end

    should "be false for a login with no membership yet" do
      assert_not create(:user).access_ended?
    end

    should "be false while a membership has no person yet" do
      other = create(:user)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: other) }

      assert_not other.access_ended?
    end
  end

  context ".lock_by_email" do
    should "lock and return the account holding the address" do
      account = create(:user, email: "held@example.com")

      assert_equal account, User.transaction { User.lock_by_email("held@example.com") }
    end

    should "normalise the address as Devise stores it, for the lookup and the check after the lock" do
      account = create(:user, email: "held@example.com")

      assert_equal account, User.transaction { User.lock_by_email("  Held@Example.COM ") }
    end

    should "refuse to run outside a transaction, where its lock would end at once" do
      create(:user, email: "held@example.com")

      assert_raises(User::NoTransaction) { User.lock_by_email("held@example.com") }
    end

    should "return nil when the account is deleted while its lock is awaited" do
      account = create(:user, email: "held@example.com")
      account.define_singleton_method(:lock!) do |*args|
        User.where(id: id).delete_all
        super(*args)
      end

      assert_nil User.stub(:find_by, account) { User.transaction { User.lock_by_email("held@example.com") } }
    end
  end

  context "clearing a login's identity" do
    setup do
      @account = create(:user, email: "first@example.com")
      @tenant = create(:tenant)
      ActsAsTenant.with_tenant(@tenant) do
        person = create(:person, tenant: @tenant, email: "renamed@example.com")
        HrisSyncIssue.record_login_address(user_id: @account.id, person_id: person.id, provider: "hibob")
      end
    end

    should "remove the login_address issues that name it" do
      @account.clear_identity!

      assert_empty HrisSyncIssue.unscoped.where(user_id: @account.id)
    end

    should "keep them when the clearing rolls back" do
      User.transaction do
        @account.clear_identity!
        raise ActiveRecord::Rollback
      end

      assert_equal 1, HrisSyncIssue.unscoped.where(user_id: @account.id).count
    end
  end
end
