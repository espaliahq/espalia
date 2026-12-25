# frozen_string_literal: true

# The login a one_admin issue's notice went to. A mark for another login reads
# as unsent, so the admin a row now names is told. The rows already marked are
# treated as told the login they name, so deploying this sends none again.
# Adding a nullable column takes no rewrite, and the backfill touches only the
# marked one_admin rows, at most one per tenant.
class AddNotifiedUserIdToHrisSyncIssues < ActiveRecord::Migration[8.1]
  def up
    add_column :hris_sync_issues, :notified_user_id, :uuid
    execute <<~SQL.squish
      UPDATE hris_sync_issues SET notified_user_id = user_id
      WHERE kind = 'one_admin' AND notified_at IS NOT NULL AND user_id IS NOT NULL
    SQL
  end

  def down
    remove_column :hris_sync_issues, :notified_user_id
  end
end
