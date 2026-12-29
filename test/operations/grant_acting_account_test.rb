# frozen_string_literal: true

require "test_helper"

# A grant change by someone with no person here names their login, so it
# reads apart from one a reconcile or a sync wrote (#1209).
class Operations::GrantActingAccountTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, name: "Ada Admin"))
      @member = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant, name: "Mo Member"))
      @personless = create(:tenant_user, tenant: @tenant, person: nil)
      @admin_with_no_person = create(:tenant_user, tenant: @tenant, role: :admin, person: nil)
    end
    @platform_admin = create(:user, global_admin: true)
  end

  def platform_admin = AuthorizationContext.new(user: @platform_admin, tenant_user: nil, person: nil)
  def as_account(account) = AuthorizationContext.new(user: account.user, tenant_user: account, person: account.person)

  def call(operation, context: platform_admin, **params)
    ActsAsTenant.with_tenant(@tenant) { "Operations::#{operation}".constantize.call(context:, params:) }
  end

  def last_event
    Rails.configuration.event_store.read.stream(EventStreamNaming.tenant_account_grants_stream(tenant: @tenant)).backward.first
  end

  {
    "OrgGraph::AddEditor" => [ "OrgGraph::RemoveEditor", AccountGrants::Events::OrgGraphEditorAdded,
                               AccountGrants::Events::OrgGraphEditorRemoved ],
    "TeamPlanning::AddPlanner" => [ "TeamPlanning::RemovePlanner", AccountGrants::Events::PlannerAdded,
                                    AccountGrants::Events::PlannerRemoved ]
  }.each do |add, (remove, added, removed)|
    should "name the platform admin's login on #{added.name.demodulize} and #{removed.name.demodulize}" do
      call(add, person_id: @member.person_id)
      assert_instance_of added, last_event
      assert_equal({ added_by_id: nil, added_by_user_id: @platform_admin.id },
                   last_event.data.slice(:added_by_id, :added_by_user_id))

      call(remove, person_id: @member.person_id)
      assert_instance_of removed, last_event
      assert_equal({ removed_by_id: nil, removed_by_user_id: @platform_admin.id },
                   last_event.data.slice(:removed_by_id, :removed_by_user_id))
    end
  end

  should "name the platform admin's login when they set a role" do
    call("Tenants::SetAccountRole", person_id: @member.person_id, role: "admin")

    assert_instance_of AccountGrants::Events::AccountRoleSet, last_event
    assert_nil last_event.data[:set_by_id]
    assert_equal @platform_admin.id, last_event.data[:set_by_user_id]
  end

  should "name the platform admin's login when they link an account" do
    person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    call("Tenants::LinkAccount", account_id: @personless.id, person_id: person.id)

    assert_instance_of AccountGrants::Events::AccountLinkedToPerson, last_event
    assert_nil last_event.data[:linked_by_id]
    assert_equal @platform_admin.id, last_event.data[:linked_by_user_id]
  end

  should "name the platform admin's login on each removal when they remove an account" do
    call("Tenants::RemoveAccount", account_id: @personless.id)

    assert_instance_of AccountGrants::Events::AccountRoleRemoved, last_event
    assert_nil last_event.data[:removed_by_id]
    assert_equal @platform_admin.id, last_event.data[:removed_by_user_id]
  end

  should "name only the person when the actor has one, as before" do
    call("OrgGraph::AddEditor", context: as_account(@admin), person_id: @member.person_id)

    assert_equal @admin.person_id, last_event.data[:added_by_id]
    assert_not last_event.data.key?(:added_by_user_id)
  end

  should "name an admin with no person by their login" do
    call("OrgGraph::AddEditor", context: as_account(@admin_with_no_person), person_id: @member.person_id)

    assert_nil last_event.data[:added_by_id]
    assert_equal @admin_with_no_person.user_id, last_event.data[:added_by_user_id]
  end
end
