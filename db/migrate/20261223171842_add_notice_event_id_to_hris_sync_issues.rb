# frozen_string_literal: true

# The notice whose delivery job the queue has yet to accept, for a
# leavings_held or one_admin issue. The jobs live in another database, so the
# mark commits with the notice and clears once the job is queued; a later
# sighting queues any job still waiting. Rows already here read as handed
# over. The column starts empty, so the key is checked without a long lock and
# the index is built concurrently. Its down drops any mark still waiting, so
# after up again that notice reads as handed over and stays in the app alone.
class AddNoticeEventIdToHrisSyncIssues < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX = "index_hris_sync_issues_on_notice_event_id"

  def up
    add_column :hris_sync_issues, :notice_event_id, :uuid, if_not_exists: true
    unless foreign_key_exists?(:hris_sync_issues, :noticed_events, column: :notice_event_id)
      add_foreign_key :hris_sync_issues, :noticed_events, column: :notice_event_id, on_delete: :nullify, validate: false
    end
    validate_foreign_key :hris_sync_issues, :noticed_events, column: :notice_event_id
    remove_index :hris_sync_issues, name: INDEX, algorithm: :concurrently if invalid_index?
    add_index :hris_sync_issues, :notice_event_id, name: INDEX, where: "notice_event_id IS NOT NULL",
                                                   algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :hris_sync_issues, name: INDEX, algorithm: :concurrently, if_exists: true
    remove_column :hris_sync_issues, :notice_event_id, if_exists: true
  end

  private

  # A concurrent build that failed leaves an invalid index of this name behind.
  def invalid_index?
    select_value(<<~SQL.squish)
      SELECT NOT indisvalid FROM pg_index WHERE indexrelid = to_regclass('#{INDEX}')
    SQL
  end
end
