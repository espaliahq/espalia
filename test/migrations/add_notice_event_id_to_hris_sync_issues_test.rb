# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261223171842_add_notice_event_id_to_hris_sync_issues")

class AddNoticeEventIdToHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :notice_event_id)
    # Moving a column breaks the plans other pooled connections prepared before.
    HrisSyncIssue.connection_pool.connections.each(&:clear_cache!)
    if @tenant
      HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all
      TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
      @tenant.delete
    end
  end

  should "read the rows already here as handed over, and step back by dropping the column alone" do
    @tenant = create(:tenant)
    migrate(:down)
    HrisSyncIssue.unscoped.insert_all!([ { id: SecureRandom.uuid, tenant_id: @tenant.id, provider: "hibob", kind: "leavings_held",
                                           counts: { would_leave: 7 }, first_seen_on: Date.current, last_seen_on: Date.current,
                                           notified_at: 1.day.ago, created_at: 1.day.ago, updated_at: 1.day.ago } ])

    migrate(:up)
    assert_nil HrisSyncIssue.unscoped.find_by!(tenant_id: @tenant.id).notice_event_id
    assert HrisSyncIssue.connection.foreign_keys(:hris_sync_issues).any? { it.column == "notice_event_id" && it.on_delete == :nullify }

    migrate(:down)
    assert_not HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :notice_event_id)
    assert HrisSyncIssue.unscoped.exists?(tenant_id: @tenant.id)
  end

  should "rebuild an index a failed concurrent build left invalid when it runs again" do
    index_validity(false)

    migrate(:up)

    assert index_validity
  end

  private

  def index_validity(set = nil)
    index = "to_regclass('#{AddNoticeEventIdToHrisSyncIssues::INDEX}')"
    HrisSyncIssue.connection.execute("UPDATE pg_index SET indisvalid = #{set} WHERE indexrelid = #{index}") unless set.nil?
    HrisSyncIssue.connection.select_value("SELECT indisvalid FROM pg_index WHERE indexrelid = #{index}")
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AddNoticeEventIdToHrisSyncIssues.new.migrate(direction) }
    HrisSyncIssue.reset_column_information
  end
end
