# frozen_string_literal: true

# A leaving_date_held issue names a person whose leaving a sync held to their
# latest return: the date the HRIS sent, and the later one the Org Graph
# holds. One row per person, with no unit or login.
#
# Rolling back deletes the leaving_date_held rows, which the old constraint refuses.
class AllowLeavingDateHeldHrisSyncIssues < ActiveRecord::Migration[8.1]
  NAME = "hris_sync_issues_names_what_its_kind_needs"
  INDEX = "index_hris_sync_issues_one_leaving_date_held_per_person"

  def up
    add_column :hris_sync_issues, :hris_left_on, :date
    add_column :hris_sync_issues, :held_left_on, :date
    remove_check_constraint :hris_sync_issues, name: NAME
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NAME
      CASE WHEN kind = 'leaving_date_held' THEN unit_id IS NULL AND user_id IS NULL AND person_id IS NOT NULL
        AND hris_left_on IS NOT NULL AND held_left_on IS NOT NULL AND hris_left_on < held_left_on
      WHEN hris_left_on IS NOT NULL OR held_left_on IS NOT NULL THEN false
      WHEN kind = 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      WHEN kind = 'one_admin' THEN unit_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
    add_index :hris_sync_issues, %i[tenant_id person_id], unique: true, where: "kind = 'leaving_date_held'", name: INDEX
  end

  def down
    execute "DELETE FROM hris_sync_issues WHERE kind = 'leaving_date_held'"
    remove_index :hris_sync_issues, name: INDEX
    remove_check_constraint :hris_sync_issues, name: NAME
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NAME
      CASE WHEN kind = 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      WHEN kind = 'one_admin' THEN unit_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
    remove_column :hris_sync_issues, :held_left_on
    remove_column :hris_sync_issues, :hris_left_on
  end
end
