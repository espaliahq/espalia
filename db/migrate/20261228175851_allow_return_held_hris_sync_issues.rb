# frozen_string_literal: true

# A return_held issue names a person whose return a sync held, as the HRIS
# dates it before the leaving the Org Graph holds: the return date the HRIS
# sent, and that leaving. One row per person, with no unit or login.
#
# Rolling back deletes the return_held rows, which the old constraint refuses.
class AllowReturnHeldHrisSyncIssues < ActiveRecord::Migration[8.1]
  NAME = "hris_sync_issues_names_what_its_kind_needs"
  INDEX = "index_hris_sync_issues_one_return_held_per_person"

  def up
    add_column :hris_sync_issues, :hris_returned_on, :date
    remove_check_constraint :hris_sync_issues, name: NAME
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NAME
      CASE WHEN kind = 'leaving_date_held' THEN unit_id IS NULL AND user_id IS NULL AND person_id IS NOT NULL
        AND hris_left_on IS NOT NULL AND held_left_on IS NOT NULL AND hris_left_on < held_left_on AND hris_returned_on IS NULL
      WHEN kind = 'return_held' THEN unit_id IS NULL AND user_id IS NULL AND person_id IS NOT NULL AND hris_left_on IS NULL
        AND hris_returned_on IS NOT NULL AND held_left_on IS NOT NULL AND hris_returned_on < held_left_on
      WHEN hris_left_on IS NOT NULL OR held_left_on IS NOT NULL OR hris_returned_on IS NOT NULL THEN false
      WHEN kind = 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      WHEN kind = 'one_admin' THEN unit_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
    add_index :hris_sync_issues, %i[tenant_id person_id], unique: true, where: "kind = 'return_held'", name: INDEX
  end

  def down
    execute "DELETE FROM hris_sync_issues WHERE kind = 'return_held'"
    remove_index :hris_sync_issues, name: INDEX
    remove_check_constraint :hris_sync_issues, name: NAME
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NAME
      CASE WHEN kind = 'leaving_date_held' THEN unit_id IS NULL AND user_id IS NULL AND person_id IS NOT NULL
        AND hris_left_on IS NOT NULL AND held_left_on IS NOT NULL AND hris_left_on < held_left_on
      WHEN hris_left_on IS NOT NULL OR held_left_on IS NOT NULL THEN false
      WHEN kind = 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      WHEN kind = 'one_admin' THEN unit_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
    remove_column :hris_sync_issues, :hris_returned_on
  end
end
