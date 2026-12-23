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
