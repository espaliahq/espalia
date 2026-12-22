# frozen_string_literal: true

require "test_helper"

class LoginAddressRepairTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @account = create(:user, email: "first@example.com", password: "old-password-1", password_confirmation: "old-password-1",
                             provider: "google_oauth2", uid: "google-uid-1")
    @person = in_tenant { create(:person, tenant: @tenant, email: "first@example.com") }
    @membership = in_tenant { create(:tenant_user, tenant: @tenant, user: @account, person: @person, role: :admin) }
    @other_admin = in_tenant { create(:tenant_user, tenant: @tenant, user: create(:user), role: :admin) }
    @person.update_columns(email: "renamed@example.com")
  end

  should "list only logins linked to a person holding another address" do
    in_tenant { create(:tenant_user, tenant: @tenant, user: create(:user, email: "settled@example.com"),
                                     person: create(:person, tenant: @tenant, email: "settled@example.com")) }

    assert_equal [ @account.id ], LoginAddressRepair.disputed_ids
  end

  should "change nothing on a dry run, and say what it would do" do
    results = LoginAddressRepair.new.call

    assert_equal [ LoginAddressRepair::Result.new(user_id: @account.id, outcome: :followed) ], results
    assert_equal "first@example.com", @account.reload.email
    assert_equal "google-uid-1", @account.uid
  end

  context "a login its person's new address is free for" do
    should "move it there with fresh credentials, and clear the issue shown for it" do
      in_tenant { HrisSyncIssue.record_login_address(user_id: @account.id, person_id: @person.id, provider: "manual") }

      repair

      @account.reload
      assert_equal "renamed@example.com", @account.email
      assert_nil @account.uid
      assert_not @account.valid_password?("old-password-1")
      assert_not @account.address_disputed?
      assert_empty HrisSyncIssue.unscoped.where(user_id: @account.id)
    end

    should "close its live connections" do
      closed = nil
      ApplicationCable::Connection.stub(:disconnect, ->(ids) { closed = ids }) { repair }

      assert_equal [ @account.id ], closed
    end
  end

  context "a login whose person's new address another login holds" do
    setup { create(:user, email: "renamed@example.com") }

    should "clear it and end its MCP access there, keeping its membership and role" do
      token = create_mcp_token

      assert_equal [ :cleared ], repair.map(&:outcome)

      assert_nil @membership.reload.person_id
      assert @membership.admin?
      assert token.reload.revoked?
      assert @account.reload.email.end_with?("@#{User::CLEARED_EMAIL_DOMAIN}")
      assert_not @account.valid_password?("old-password-1")
    end
  end

  context "a cleared admin who had left, whose old address a leaver holds" do
    setup do
      create(:user, email: "renamed@example.com")
      @person.update_columns(status: "inactive")
      in_tenant do
        create(:person, tenant: @tenant, email: "first@example.com", status: "inactive")
        @other_admin.update!(person: create(:person, tenant: @tenant, email: @other_admin.user.email))
        member = create(:user)
        create(:tenant_user, tenant: @tenant, user: member, person: create(:person, tenant: @tenant, email: member.email))
        HrisSyncIssue.check_no_admin
      end
    end

    should "tell the admin left in charge nothing again, as their sole charge never lapsed" do
      told = -> { Noticed::Event.where(type: "SoleAdminNotifier").flat_map { it.notifications.map(&:recipient) } }
      assert_equal [ @other_admin.user ], told.call

      assert_equal [ :cleared ], repair.map(&:outcome)

      assert_equal [ @other_admin.user ], told.call
      assert in_tenant { HrisSyncIssue.exists?(kind: "one_admin", user_id: @other_admin.user_id) }
    end
  end

  should "count, on a dry run, the grants a clear would leave on the membership it unlinks, and change nothing" do
    create(:user, email: "renamed@example.com")
    @membership.update_columns(org_graph_editor: true)

    result = LoginAddressRepair.new.call.sole

    assert_equal [ :cleared, { admin: 1, org_graph_editor: 1 } ], [ result.outcome, result.stranded ]
    assert_equal @person.id, @membership.reload.person_id
  end

  should "count, for a login it would clear, the grants on its memberships with no person too" do
    create(:user, email: "renamed@example.com")
    elsewhere = create(:tenant)
    create(:tenant_user, tenant: elsewhere, user: @account, role: :admin, person: nil)
    create(:tenant_user, tenant: elsewhere, user: create(:user), role: :admin)

    assert_equal({ admin: 2 }, LoginAddressRepair.new.call.sole.stranded)
  end

  should "count alike, dry and written, the grants a clear ends where a leaver holds the old address and the ones it leaves" do
    create(:user, email: "renamed@example.com")
    in_tenant { create(:person, tenant: @tenant, email: "first@example.com", status: "inactive") }
    elsewhere = create(:tenant)
    create(:tenant_user, tenant: elsewhere, user: @account, role: :admin, person: nil)
    create(:tenant_user, tenant: elsewhere, user: create(:user), role: :admin)

    dry = LoginAddressRepair.new.call.sole
    written = LoginAddressRepair.new(write: true).call([ @account.id ]).sole

    assert_equal [ :cleared, { admin: 1 }, { admin: 1 } ], [ dry.outcome, dry.stranded, dry.ending ]
    assert_equal [ dry.outcome, dry.stranded, dry.ending ], [ written.outcome, written.stranded, written.ending ]
    assert_not_nil TenantUser.unscoped.find(@membership.id).forgotten_at
  end

  should "report a login that fails by id and its error's class, and settle the rest" do
    second = create(:user, email: "second@example.com")
    in_tenant { create(:tenant_user, tenant: @tenant, user: second, person: create(:person, tenant: @tenant, email: "moved@example.com")) }
    failing = @account.id
    repair = LoginAddressRepair.new(write: true)
    repair.define_singleton_method(:apply) do |login, *rest|
      raise ActiveRecord::StatementInvalid, "refused" if login.id == failing

      super(login, *rest)
    end

    results = repair.call.index_by(&:user_id)

    assert_equal [ :failed, "ActiveRecord::StatementInvalid" ], [ results[failing].outcome, results[failing].error ]
    assert_equal "first@example.com", @account.reload.email
    assert_equal :followed, results[second.id].outcome
    assert_equal "moved@example.com", second.reload.email
  end

  should "skip a login deleted before it is settled" do
    ids = LoginAddressRepair.disputed_ids
    TenantUser.where(user_id: @account.id).delete_all
    @account.delete

    assert_empty LoginAddressRepair.new(write: true).call(ids)
  end

  should "not list a login whose person's address differs only in case" do
    @person.update_columns(email: "First@Example.com")

    assert_empty LoginAddressRepair.disputed_ids
  end

  context "a login whose own address another person now holds" do
    setup do
      create(:user, email: "renamed@example.com")
      @holder = in_tenant { create(:person, tenant: @tenant, email: "first@example.com") }
    end

    should "clear it, so the holder gets a login of their own" do
      assert_equal [ :cleared ], repair.map(&:outcome)

      assert @account.reload.email.end_with?("@#{User::CLEARED_EMAIL_DOMAIN}")
      assert_nil @membership.reload.person_id
      holder_login = @holder.reload.ensure_user!
      assert_not_equal @account, holder_login
    end

    should "refuse when it is the only admin able to sign in, and change nothing" do
      @other_admin.update_columns(role: "member")

      assert_equal [ :last_admin ], repair.map(&:outcome)

      assert_equal "first@example.com", @account.reload.email
      assert_equal @person.id, @membership.reload.person_id
    end

    should "refuse when its only admin membership is linked to a person who has left" do
      @other_admin.update_columns(role: "member")
      @person.update_columns(status: "inactive")

      assert_equal [ :last_admin ], repair.map(&:outcome)

      assert_equal @person.id, @membership.reload.person_id
      in_tenant { HrisSyncIssue.check_no_admin }
      assert in_tenant { HrisSyncIssue.exists?(kind: "no_admin") }
    end

    should "refuse when the only other admin is a login with no person whose address names a leaver" do
      in_tenant { create(:person, tenant: @tenant, email: @other_admin.user.email, status: "inactive") }

      assert_equal [ :last_admin ], repair.map(&:outcome)

      assert_equal "first@example.com", @account.reload.email
    end

    should "count an admin whose own login is disputed as unable to sign in" do
      other = @other_admin.user
      @other_admin.update_columns(person_id: in_tenant { create(:person, tenant: @tenant, email: "elsewhere@example.com") }.id)

      assert other.address_disputed?
      assert_includes repair.map(&:outcome), :last_admin
    end
  end

  context "a login linked in two tenants whose people now hold different addresses" do
    setup do
      @second = create(:tenant)
      @second_person = ActsAsTenant.with_tenant(@second) { create(:person, tenant: @second, email: "first@example.com") }
      @second_membership = ActsAsTenant.with_tenant(@second) do
        create(:tenant_user, tenant: @second, user: @account, person: @second_person)
      end
    end

    should "unlink it only where its person moved" do
      assert_equal [ :unlinked ], repair.map(&:outcome)

      assert_nil @membership.reload.person_id
      assert_equal @second_person.id, @second_membership.reload.person_id
      assert_equal "first@example.com", @account.reload.email
    end

    should "leave it for an operator when another person holds its address where it moved" do
      in_tenant { create(:person, tenant: @tenant, email: "first@example.com") }

      assert_equal [ :still_linked ], repair.map(&:outcome)

      assert_equal @person.id, @membership.reload.person_id
    end
  end

  private

  def repair = LoginAddressRepair.new(write: true).call

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def create_mcp_token
    client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    Mcp::AccessToken.create!(application: client, resource_owner_id: @account.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end
end
