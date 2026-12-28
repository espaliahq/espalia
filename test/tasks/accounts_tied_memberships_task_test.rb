# frozen_string_literal: true

require "test_helper"
require "rake"

class AccountsTiedMembershipsTaskTest < ActiveSupport::TestCase
  TASK = "accounts:tied_memberships"

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @ada = create(:person, tenant: @tenant, email: "ada@example.com")
      @account = create(:tenant_user, tenant: @tenant, role: :admin, user: create(:user, email: "ada@example.com"))
      @account.link_to!(@ada, match: :admin)
      AccountGrants::Repository.new.with_grants do |grants|
        grants.unlink_account(tenant_user_id: @account.id, effective_on: @tenant.today, reason: :cleared)
      end
    end
    @account.user.update_columns(email: "moved@example.com")
    TenantUser.unscoped.where(id: @account.id).update_all(tied_person_id: nil)
  end

  teardown { Rake::Task[TASK].reenable }

  def run_task = capture_io { Rake::Task[TASK].invoke }.first

  should "list nothing while the person is still here" do
    assert_equal "none\n", run_task
  end

  should "list a membership whose person has left, and say when it holds the last admin" do
    @ada.update_columns(status: "inactive")

    assert_equal "[#{@tenant.id}] 1 stop being admitted, 1 of them admins; that leaves no admitted admin: #{@account.id}\n", run_task
    assert_nil TenantUser.unscoped.find(@account.id).tied_person_id
  end

  should "say when an admitted admin remains" do
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    @ada.update_columns(status: "inactive")

    assert_equal "[#{@tenant.id}] 1 stop being admitted, 1 of them admins; an admitted admin remains: #{@account.id}\n", run_task
  end

  should "say when the tenant has no admitted admin already" do
    @account.update_columns(role: "member")
    @ada.update_columns(status: "inactive")

    assert_equal "[#{@tenant.id}] 1 stop being admitted, 0 of them admins; it already has no admitted admin: #{@account.id}\n", run_task
  end

  should "run before the migration adds the column" do
    @ada.update_columns(status: "inactive")
    ActiveRecord::Base.connection.remove_column :tenant_users, :tied_person_id
    TenantUser.reset_column_information

    assert_includes run_task, "1 stop being admitted"
  ensure
    TenantUser.reset_column_information
  end

  should "list a membership whose linked person was destroyed, as the deploy's reconcile will tie it" do
    gone = ActsAsTenant.with_tenant(@tenant) do
      admin = create(:tenant_user, tenant: @tenant, role: :admin, user: create(:user, email: "bo@example.com"))
      bo = create(:person, tenant: @tenant, email: "bo@example.com")
      admin.link_to!(bo, match: :admin)
      @account.update_columns(role: "member")
      bo.destroy!
      admin
    end
    assert_nil gone.reload.person_id

    assert_equal "[#{@tenant.id}] 1 stop being admitted, 1 of them admins; that leaves no admitted admin: #{gone.id}\n", run_task
    assert_equal 0, Rails.configuration.event_store.read.stream(EventStreamNaming.tenant_account_grants_stream(tenant: @tenant))
      .of_type([ AccountGrants::Events::AccountUnlinkedFromPerson ]).to_a.count { it.data[:tenant_user_id] == gone.id }
  end

  should "skip a membership an admin unlinked" do
    ActsAsTenant.with_tenant(@tenant) do
      @account.reload.link_to!(@ada, match: :admin)
      AccountGrants::CommandHandler.new.unlink_account(@account.reload)
    end
    @ada.update_columns(status: "inactive")

    assert_equal "none\n", run_task
  end
end
