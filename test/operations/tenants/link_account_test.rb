# frozen_string_literal: true

require "test_helper"

# An admin links an account with no person to a person here (#994).
class Operations::Tenants::LinkAccountTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin_person = create(:person, tenant: @tenant)
      @admin = create(:tenant_user, tenant: @tenant, person: @admin_person, role: :admin)
      @leaver = create(:person, tenant: @tenant, status: "inactive")
      @login = create(:user, email: "moved@example.com")
      @refused = create(:tenant_user, tenant: @tenant, user: @login, person: nil)
      @chosen = create(:person, tenant: @tenant)
    end
    @refused.update_columns(tied_person_id: @leaver.id)
    @context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin_person)
  end

  def call(params, context: @context)
    ActsAsTenant.with_tenant(@tenant) { Operations::Tenants::LinkAccount.call(context:, params:) }
  end

  should "link a refused account to someone admitted, admitting it from then on and naming the admin" do
    assert_not @login.admitted_to?(@tenant)

    assert_equal({ account_id: @refused.id, person_id: @chosen.id }, call({ account_id: @refused.id, person_id: @chosen.id }))

    assert_equal @chosen.id, @refused.reload.person_id
    assert @login.admitted_to?(@tenant)
    linked = Rails.configuration.event_store.read.of_type(AccountGrants::Events::AccountLinkedToPerson).to_a.last
    assert_equal [ @admin_person.id, "admin" ], linked.data.values_at(:linked_by_id, :match)
  end

  should "name the account by its typeid too" do
    call({ account_id: @refused.to_param, person_id: @chosen.id })

    assert_equal @chosen.id, @refused.reload.person_id
  end

  should "refuse a member who is not an admin" do
    member = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant)) }
    context = AuthorizationContext.new(user: member.user, tenant_user: member, person: member.person)

    assert_raises(Pundit::NotAuthorizedError) { call({ account_id: @refused.id, person_id: @chosen.id }, context:) }
    assert_nil @refused.reload.person_id
  end

  should "refuse a person who already has an account, has left, or isn't here" do
    { @admin_person.id => "already has an account", @leaver.id => "has left", SecureRandom.uuid_v7 => "no person has that id" }.each do |person_id, refusal|
      error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @refused.id, person_id: }) }
      assert_match refusal, error.message
    end
    assert_nil @refused.reload.person_id
  end

  should "refuse a person another account with no person is tied to" do
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, person: nil).update_columns(tied_person_id: @chosen.id)
    end

    error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @refused.id, person_id: @chosen.id }) }

    assert_match "another account is tied to that person", error.message
    assert_nil @refused.reload.person_id
  end

  should "refuse an account tied to someone forgotten, offering removal" do
    @leaver.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

    error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @refused.id, person_id: @chosen.id }) }

    assert_match "remove it instead", error.message
    assert_nil @refused.reload.person_id
  end

  should "refuse an account that already has a person" do
    error = assert_raises(Operations::Base::ParameterError) { call({ account_id: @admin.id, person_id: @chosen.id }) }

    assert_match "no account with no person", error.message
  end
end
