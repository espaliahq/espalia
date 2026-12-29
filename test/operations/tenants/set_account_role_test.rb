# frozen_string_literal: true

require "test_helper"

# Setting an account's role through the operation the users screen and MCP share (#540).
class Operations::Tenants::SetAccountRoleTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin_person = create(:person, tenant: @tenant)
      @admin = create(:tenant_user, tenant: @tenant, person: @admin_person, role: :admin)
      @member = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant), role: :member)
    end
    @context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin_person)
  end

  def call(params, context: @context)
    ActsAsTenant.with_tenant(@tenant) { Operations::Tenants::SetAccountRole.call(context:, params:) }
  end

  should "make a member an admin, naming the admin who did" do
    assert_equal({ account_id: @member.id, person_id: @member.person_id, role: "admin" },
                 call({ person_id: @member.person_id, role: "admin" }))

    assert_equal "admin", @member.reload.role
    set = Rails.configuration.event_store.read.of_type(AccountGrants::Events::AccountRoleSet).to_a.last
    assert_equal @admin_person.id, set.data[:set_by_id]
  end

  should "refuse to demote the last admin" do
    error = assert_raises(Operations::Base::ParameterError) { call({ person_id: @admin.person_id, role: "member" }) }

    assert_match "last tenant administrator", error.message
    assert_equal "admin", @admin.reload.role
  end

  should "refuse a role it doesn't know, and a person with no account" do
    assert_raises(Operations::Base::ParameterError) { call({ person_id: @member.person_id, role: "owner" }) }
    stranger = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    assert_raises(Operations::Base::ParameterError) { call({ person_id: stranger.id, role: "admin" }) }
  end

  should "refuse a person with two accounts, rather than change either" do
    second = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: @member.person, role: :member) }

    error = assert_raises(Operations::Base::ParameterError) { call({ person_id: @member.person_id, role: "admin" }) }

    assert_match "more than one account", error.message
    assert_equal [ "member", "member" ], [ @member, second ].map { it.reload.role }
  end

  context "for an account with no person, named by account_id" do
    setup do
      @personless = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: nil, role: :member) }
    end

    should "promote it, and demote it again while another admin remains" do
      assert_equal({ account_id: @personless.id, person_id: nil, role: "admin" }, call({ account_id: @personless.id, role: "admin" }))
      assert_equal "member", call({ account_id: @personless.to_param, role: "member" })[:role]
      assert @personless.reload.member?
    end

    should "refuse to demote it when it is the last admin" do
      ActsAsTenant.with_tenant(@tenant) do
        call({ account_id: @personless.id, role: "admin" })
        AccountGrants::CommandHandler.new.set_role(@admin, "member")
      end

      error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @personless.id, role: "member" }) }

      assert_match "last tenant administrator", error.message
      assert @personless.reload.admin?
    end

    should "refuse both ids, neither, an account that has a person, and an unknown id" do
      [
        { account_id: @personless.id, person_id: @member.person_id },
        {},
        { account_id: @member.id },
        { account_id: SecureRandom.uuid_v7 }
      ].each do |named|
        assert_raises(Operations::Base::ParameterError, named.inspect) { call({ **named, role: "admin" }) }
      end
      assert [ @personless, @member ].all? { it.reload.member? }
    end

    should "word its refusals of both ids and of neither as before" do
      both = assert_raises(Operations::Base::ParameterError) { call({ account_id: @personless.id, person_id: @member.person_id, role: "admin" }) }
      neither = assert_raises(Operations::Base::ParameterError) { call({ role: "admin" }) }

      assert_equal "person_id: give a person_id or an account_id, not both", both.message
      assert_equal "person_id: give a person_id, or an account_id for an account with no person", neither.message
    end

    should "refuse an account from another tenant, by raw and by typed id, as no account" do
      other = create(:tenant)
      theirs = ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, person: nil, role: :member) }

      [ theirs.id, theirs.to_param ].each do |id|
        error = assert_raises(Operations::Base::ParameterError, id) { call({ account_id: id, role: "admin" }) }
        assert_match "no account with no person has that id here", error.message
      end
      assert theirs.reload.member?
    end

    should "refuse a forgotten account's id, and an ended one's" do
      @personless.update_columns(forgotten_at: Time.current)
      error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @personless.id, role: "admin" }) }
      assert_match "no account with no person has that id here", error.message

      @personless.update_columns(forgotten_at: nil)
      ended = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, status: "inactive") }
      @personless.update_columns(tied_person_id: ended.id)
      assert_raises(Operations::Tenants::SetAccountRole::AccountRefused) { call({ account_id: @personless.id, role: "admin" }) }
    end

    should "refuse it when its tied person leaves between the check and the grants lock" do
      here = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
      @personless.update_columns(tied_person_id: here.id)
      handler = AccountGrants::CommandHandler.new
      handler.define_singleton_method(:hold_live_accounts) do
        Person.unscoped.where(id: here.id).update_all(status: "inactive")
        super()
      end

      error = AccountGrants::CommandHandler.stub(:new, handler) do
        assert_raises(Operations::Tenants::SetAccountRole::AccountRefused) { call({ account_id: @personless.id, role: "admin" }) }
      end

      assert_match TenantUser::NO_ONE_HERE, error.message
      assert @personless.reload.member?
    end

    should "change the role of an account linked in the table, whatever tie the stream still holds" do
      gone = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
      ActsAsTenant.with_tenant(@tenant) do
        AccountGrants::Repository.new.with_grants do |grants|
          grants.tie_account(tenant_user_id: @personless.id, person_id: gone.id, effective_on: Date.current)
        end
      end
      Person.unscoped.where(id: gone.id).update_all(status: "inactive")
      present = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
      @personless.update_columns(person_id: present.id, tied_person_id: nil)

      ActsAsTenant.with_tenant(@tenant) { AccountGrants::CommandHandler.new.set_role(@personless.reload, "admin") }

      assert @personless.reload.admin?
    end

    context "tied to someone no longer here" do
      setup do
        @gone = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, status: "inactive") }
        @personless.update_columns(tied_person_id: @gone.id)
      end

      should "refuse to promote it, saying so" do
        error = assert_raises(Operations::Tenants::SetAccountRole::AccountRefused) { call({ account_id: @personless.id, role: "admin" }) }

        assert_match TenantUser::NO_ONE_HERE, error.message
        assert @personless.reload.member?
      end

      should "be refused by the handler too, under the grants lock" do
        handler = AccountGrants::CommandHandler.new

        assert_raises(AccountGrants::Aggregate::RoleRefused) do
          ActsAsTenant.with_tenant(@tenant) { handler.set_role(@personless, "admin") }
        end
        assert @personless.reload.member?
      end

      should "let it be made a member" do
        @personless.update_columns(role: "admin")

        result = call({ account_id: @personless.id, role: "member" })

        assert_equal "member", result[:role]
        assert @personless.reload.member?
      end

      should "let the handler make it a member too" do
        @personless.update_columns(role: "admin")

        ActsAsTenant.with_tenant(@tenant) { AccountGrants::CommandHandler.new.set_role(@personless, "member") }

        assert @personless.reload.member?
      end

      should "let it be made a member when it is the only admin row, as it counts as no admin" do
        @admin.update_columns(role: "member")
        @personless.update_columns(role: "admin")

        ActsAsTenant.with_tenant(@tenant) { AccountGrants::CommandHandler.new.set_role(@personless, "member") }

        assert @personless.reload.member?
        assert_not TenantUser.where(tenant: @tenant, role: "admin").exists?
      end

      should "leave it out of the last-admin count, as before" do
        @personless.update_columns(role: "admin")

        error = assert_raises(Operations::Base::ParameterError) { call({ person_id: @admin.person_id, role: "member" }) }

        assert_match "last tenant administrator", error.message
        assert @admin.reload.admin?
      end
    end

    should "refuse a member, as for a person" do
      context = AuthorizationContext.new(user: @member.user, tenant_user: @member, person: @member.person)

      assert_raises(Pundit::NotAuthorizedError) { call({ account_id: @personless.id, role: "admin" }, context:) }
      assert @personless.reload.member?
    end
  end

  should "refuse a member" do
    context = AuthorizationContext.new(user: @member.user, tenant_user: @member, person: @member.person)

    assert_raises(Pundit::NotAuthorizedError) { call({ person_id: @member.person_id, role: "admin" }, context:) }
    assert_equal "member", @member.reload.role
  end
end
