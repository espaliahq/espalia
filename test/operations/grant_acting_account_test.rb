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

  def added_by_names = call("OrgGraph::Editors", context: as_account(@admin))[:editors].to_h { [ it[:name], it[:added_by] ] }

  def editor_change_by = call("OrgGraph::Activity", context: as_account(@admin))[:groups].map { it[:by] }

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
      assert_equal({ added_by_id: nil, added_by_user_id: @platform_admin.id, as_platform_admin: true },
                   last_event.data.slice(:added_by_id, :added_by_user_id, :as_platform_admin))

      call(remove, person_id: @member.person_id)
      assert_instance_of removed, last_event
      assert_equal({ removed_by_id: nil, removed_by_user_id: @platform_admin.id, as_platform_admin: true },
                   last_event.data.slice(:removed_by_id, :removed_by_user_id, :as_platform_admin))
    end
  end

  should "name the platform admin's login when they set a role" do
    call("Tenants::SetAccountRole", person_id: @member.person_id, role: "admin")

    assert_instance_of AccountGrants::Events::AccountRoleSet, last_event
    assert_nil last_event.data[:set_by_id]
    assert_equal @platform_admin.id, last_event.data[:set_by_user_id]
    assert last_event.data[:as_platform_admin]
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
    assert_equal @admin_with_no_person.id, last_event.data[:acting_account_id]
    assert_not last_event.data.key?(:as_platform_admin)
  end

  context "the editor list" do
    should "say a platform admin gave the grant, and never their address" do
      call("OrgGraph::AddEditor", person_id: @member.person_id)

      assert_equal({ "Mo Member" => HrisLeavingsConfirmation::PLATFORM_ADMIN }, added_by_names)
    end

    should "keep saying a platform admin gave it after they lose the flag or join the tenant" do
      call("OrgGraph::AddEditor", person_id: @member.person_id)
      @platform_admin.update_columns(global_admin: false)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @platform_admin, person: nil) }

      assert_equal({ "Mo Member" => HrisLeavingsConfirmation::PLATFORM_ADMIN }, added_by_names)
    end

    should "say an admin with no person gave it, then a former member once their membership is forgotten" do
      call("OrgGraph::AddEditor", context: as_account(@admin_with_no_person), person_id: @member.person_id)
      assert_equal({ "Mo Member" => HrisLeavingsConfirmation::AN_ADMIN }, added_by_names)

      @admin_with_no_person.update_columns(forgotten_at: Time.current)
      assert_equal({ "Mo Member" => Person::FORMER_MEMBER }, added_by_names)
    end

    should "name an admin who has been linked to a person since" do
      call("OrgGraph::AddEditor", context: as_account(@admin_with_no_person), person_id: @member.person_id)
      ActsAsTenant.with_tenant(@tenant) { @admin_with_no_person.update_columns(person_id: create(:person, tenant: @tenant, name: "Lin Later").id) }

      assert_equal({ "Mo Member" => "Lin Later" }, added_by_names)
    end

    should "leave a grant a reconcile recorded with no granter" do
      @member.update_columns(org_graph_editor: true)
      ActsAsTenant.with_tenant(@tenant) { AccountGrants::CommandHandler.new.add(:org_graph_editor, @member, already_held: true) }

      assert_equal({ "Mo Member" => nil }, added_by_names)
    end
  end

  context "the organisation's activity" do
    should "say a platform admin made someone an editor, not the provider" do
      call("OrgGraph::AddEditor", person_id: @member.person_id)

      assert_equal [ HrisLeavingsConfirmation::PLATFORM_ADMIN ], editor_change_by
    end

    should "say an admin with no person took the grant back, then a former member once forgotten" do
      call("OrgGraph::AddEditor", person_id: @member.person_id)
      call("OrgGraph::RemoveEditor", context: as_account(@admin_with_no_person), person_id: @member.person_id)

      assert_equal [ HrisLeavingsConfirmation::AN_ADMIN, HrisLeavingsConfirmation::PLATFORM_ADMIN ], editor_change_by

      @admin_with_no_person.update_columns(forgotten_at: Time.current)

      assert_equal [ Person::FORMER_MEMBER, HrisLeavingsConfirmation::PLATFORM_ADMIN ], editor_change_by
    end

    should "not name whoever the forgotten admin's login comes back as" do
      call("OrgGraph::AddEditor", context: as_account(@admin_with_no_person), person_id: @member.person_id)
      login = @admin_with_no_person.user
      @admin_with_no_person.update_columns(user_id: nil, forgotten_at: Time.current)
      ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: login, person: create(:person, tenant: @tenant, name: "Pat New"))
      end

      assert_equal [ Person::FORMER_MEMBER ], editor_change_by
      assert_equal({ "Mo Member" => Person::FORMER_MEMBER }, added_by_names)
    end
  end
end
