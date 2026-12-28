# frozen_string_literal: true

# A leaving_unwritten issue names a person whose leaving a sync let through
# and couldn't write, while a hold stands: one row per person.
#
# Rolling back deletes the leaving_unwritten rows.
class AllowLeavingUnwrittenHrisSyncIssues < ActiveRecord::Migration[8.1]
  INDEX = "index_hris_sync_issues_one_leaving_unwritten_per_person"

  def up
    add_index :hris_sync_issues, %i[tenant_id person_id], unique: true, where: "kind = 'leaving_unwritten'", name: INDEX
  end

  def down
    execute "DELETE FROM hris_sync_issues WHERE kind = 'leaving_unwritten'"
    remove_index :hris_sync_issues, name: INDEX
  end
end
