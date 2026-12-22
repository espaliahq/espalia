# frozen_string_literal: true

# When a leavings_held or one_admin issue's notice went out; nil until it
# has, so the next sighting sends it. The rows already here had their one
# try at a notice, so deploying this sends none again.
class AddNotifiedAtToHrisSyncIssues < ActiveRecord::Migration[8.1]
  def up
    add_column :hris_sync_issues, :notified_at, :datetime
    execute <<~SQL.squish
      UPDATE hris_sync_issues SET notified_at = created_at WHERE kind IN ('leavings_held', 'one_admin')
    SQL
  end

  def down
    remove_column :hris_sync_issues, :notified_at
  end
end
