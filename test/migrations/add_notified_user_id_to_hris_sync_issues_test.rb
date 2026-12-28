# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261223171614_add_notified_user_id_to_hris_sync_issues")

class AddNotifiedUserIdToHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :notified_user_id)
    # Moving a column breaks the plans other pooled connections prepared before.
    HrisSyncIssue.connection_pool.connections.each(&:clear_cache!)
    if @tenant
      Noticed::Notification.where(event: Noticed::Event.where("params->>'tenant_id' = ?", @tenant.id)).delete_all
      Noticed::Event.where("params->>'tenant_id' = ?", @tenant.id).delete_all
      HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all
      user_ids = TenantUser.unscoped.where(tenant_id: @tenant.id).pluck(:user_id)
      TenantUser.unscoped.where(tenant_id: @tenant.id).delete_all
      User.where(id: user_ids).delete_all
      Person.unscoped.where(tenant_id: @tenant.id).delete_all
      TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
      @tenant.delete
    end
  end

  should "keep a sole-admin row marked before the deploy marked for its login, so deploying sends nothing" do
    @tenant = create(:tenant)
    admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
    create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
    migrate(:down)
    insert_issue(kind: "one_admin", provider: "espalia", user_id: admin.user_id, notified_at: 1.day.ago)
    insert_issue(kind: "leavings_held", counts: { would_leave: 7, missing: 7, inactive: 0, employed: 40 }, notified_at: 1.day.ago)

    migrate(:up)

    marks = HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).pluck(:kind, :notified_user_id).to_h
    assert_equal({ "one_admin" => admin.user_id, "leavings_held" => nil }, marks)
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.check_one_admin }
    assert_empty Noticed::Event.where("params->>'tenant_id' = ?", @tenant.id)
  end

  should "leave an unmarked sole-admin row unmarked, and step back by dropping the column alone" do
    @tenant = create(:tenant)
    user = create(:user)
    migrate(:down)
    insert_issue(kind: "one_admin", provider: "espalia", user_id: user.id)

    migrate(:up)
    assert_nil HrisSyncIssue.unscoped.find_by!(tenant_id: @tenant.id).notified_user_id

    migrate(:down)
    assert_not HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :notified_user_id)
    assert_equal user.id, HrisSyncIssue.unscoped.find_by!(tenant_id: @tenant.id).user_id
  end

  private

  def insert_issue(**attributes)
    row = { id: SecureRandom.uuid, tenant_id: @tenant.id, provider: "hibob", first_seen_on: Date.current,
            last_seen_on: Date.current, created_at: 1.day.ago, updated_at: 1.day.ago, **attributes }
    HrisSyncIssue.unscoped.insert_all!([ row ])
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AddNotifiedUserIdToHrisSyncIssues.new.migrate(direction) }
    HrisSyncIssue.reset_column_information
  end
end
