# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261222041732_add_notified_at_to_hris_sync_issues")

class AddNotifiedAtToHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :notified_at)
    HrisSyncIssue.reset_column_information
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

  should "mark the holds and sole-admin rows already standing as told, so deploying sends nothing" do
    @tenant = create(:tenant)
    admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
    create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
    migrate(:down)
    insert_issue(kind: "one_admin", provider: "espalia", user_id: admin.user_id)
    insert_issue(kind: "leavings_held", counts: { would_leave: 7, missing: 7, inactive: 0, employed: 40 })
    insert_issue(kind: "in_structure", unit_id: SecureRandom.uuid)

    migrate(:up)

    told = HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).pluck(:kind, :notified_at).to_h
    assert told["one_admin"] && told["leavings_held"]
    assert_nil told["in_structure"]
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.check_one_admin
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 7, inactive: 0, employed: 40, today: Date.current)
    end
    assert_empty Noticed::Event.where("params->>'tenant_id' = ?", @tenant.id)
  end

  private

  def insert_issue(**attributes)
    row = { id: SecureRandom.uuid, tenant_id: @tenant.id, provider: "hibob", first_seen_on: Date.current,
            last_seen_on: Date.current, created_at: 1.day.ago, updated_at: 1.day.ago, **attributes }
    HrisSyncIssue.unscoped.insert_all!([ row ])
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AddNotifiedAtToHrisSyncIssues.new.migrate(direction) }
    HrisSyncIssue.reset_column_information
  end
end
