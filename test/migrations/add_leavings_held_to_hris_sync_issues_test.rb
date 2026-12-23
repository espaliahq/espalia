# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261211183714_add_leavings_held_to_hris_sync_issues")

class AddLeavingsHeldToHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :counts)
    HrisSyncIssue.reset_column_information
    # Moving a column breaks the plans other pooled connections prepared before.
    HrisSyncIssue.connection_pool.connections.each(&:clear_cache!)
    HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all if @tenant
    TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all if @tenant
    @tenant&.delete
  end

  should "roll back while a leavings_held row exists, keeping the other kinds" do
    @tenant = create(:tenant)
    unit_id = SecureRandom.uuid
    insert_issue(kind: "in_structure", unit_id:)
    insert_issue(kind: "leavings_held", counts: { would_leave: 6, missing: 6, inactive: 0, employed: 10 }.to_json)

    migrate(:down)

    connection = HrisSyncIssue.connection
    assert_equal [ unit_id ], connection.select_values("SELECT unit_id FROM hris_sync_issues WHERE tenant_id = #{connection.quote(@tenant.id)}")
    assert_not connection.column_exists?(:hris_sync_issues, :counts)
    assert_not connection.index_name_exists?(:hris_sync_issues, AddLeavingsHeldToHrisSyncIssues::INDEX)
  end

  should "keep one leavings_held row per tenant" do
    @tenant = create(:tenant)
    insert_issue(kind: "leavings_held", counts: "{}")

    assert_raises(ActiveRecord::RecordNotUnique) { insert_issue(kind: "leavings_held", counts: "{}") }
  end

  private

  def insert_issue(**attributes)
    row = { id: SecureRandom.uuid, tenant_id: @tenant.id, provider: "hibob", first_seen_on: Date.current,
            last_seen_on: Date.current, created_at: Time.current, updated_at: Time.current, **attributes }
    HrisSyncIssue.unscoped.insert_all!([ row ])
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AddLeavingsHeldToHrisSyncIssues.new.migrate(direction) }
  end
end
