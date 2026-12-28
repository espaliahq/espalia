# frozen_string_literal: true

require "test_helper"

# An admin removes an account with no person (#1031).
class Operations::Tenants::RemoveAccountTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin_person = create(:person, tenant: @tenant)
      @admin = create(:tenant_user, tenant: @tenant, person: @admin_person, role: :admin)
      @account = create(:tenant_user, tenant: @tenant, person: nil)
    end
    @context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin_person)
  end

  def call(params, context: @context)
    ActsAsTenant.with_tenant(@tenant) { Operations::Tenants::RemoveAccount.call(context:, params:) }
  end

  should "remove an account with no person, by its id or its typeid" do
    other = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: nil) }

    assert_equal({ account_id: @account.id }, call({ account_id: @account.id }))
    call({ account_id: other.to_param })

    assert_not TenantUser.exists?(id: [ @account.id, other.id ])
    assert_equal 2, TenantUser.unscoped.where(id: [ @account.id, other.id ]).where.not(forgotten_at: nil).count
  end

  should "refuse a member who is not an admin" do
    member = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant)) }
    context = AuthorizationContext.new(user: member.user, tenant_user: member, person: member.person)

    assert_raises(Pundit::NotAuthorizedError) { call({ account_id: @account.id }, context:) }
    assert TenantUser.exists?(@account.id)
  end

  should "refuse an account with a person, as one that isn't an account with no person" do
    error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @admin.id }) }

    assert_match "no account with no person", error.message
    assert TenantUser.exists?(@admin.id)
  end

  should "refuse the last admin, even removing its own account, saying so" do
    @admin.update_columns(role: "member")
    @account.update_columns(role: "admin")
    context = AuthorizationContext.new(user: @account.user, tenant_user: @account, person: nil)

    error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @account.id }, context:) }

    assert_match "last tenant administrator", error.message
    assert TenantUser.exists?(@account.id)
  end
end
