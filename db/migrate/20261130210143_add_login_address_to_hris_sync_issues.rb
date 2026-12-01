# frozen_string_literal: true

# A login_address issue names a login whose address no longer matches the
# person it is linked to here, by id only. It names no unit.
#
# Rolling back deletes the login_address rows, as the restored NOT NULL on
# unit_id refuses them. They are a rebuildable list: each login they name is
# still found from the logins and people, as the settle task finds it.
class AddLoginAddressToHrisSyncIssues < ActiveRecord::Migration[8.1]
  CONSTRAINT = "hris_sync_issues_names_a_unit_or_a_login"

  def up
    change_column_null :hris_sync_issues, :unit_id, true
    add_column :hris_sync_issues, :user_id, :uuid
    add_column :hris_sync_issues, :person_id, :uuid
    add_index :hris_sync_issues, %i[tenant_id kind user_id], unique: true, where: "user_id IS NOT NULL"
    add_check_constraint :hris_sync_issues, "(kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL)",
                         name: CONSTRAINT
  end

  def down
    execute "DELETE FROM hris_sync_issues WHERE kind = 'login_address'"
    remove_check_constraint :hris_sync_issues, name: CONSTRAINT
    remove_index :hris_sync_issues, %i[tenant_id kind user_id]
    remove_column :hris_sync_issues, :person_id
    remove_column :hris_sync_issues, :user_id
    change_column_null :hris_sync_issues, :unit_id, false
  end
end
