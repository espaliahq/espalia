# frozen_string_literal: true

# A login_address issue names a login whose address no longer matches the
# person it is linked to here, by id only. It names no unit.
class AddLoginAddressToHrisSyncIssues < ActiveRecord::Migration[8.1]
  def change
    change_column_null :hris_sync_issues, :unit_id, true
    add_column :hris_sync_issues, :user_id, :uuid
    add_column :hris_sync_issues, :person_id, :uuid
    add_index :hris_sync_issues, %i[tenant_id kind user_id], unique: true, where: "user_id IS NOT NULL"
    add_check_constraint :hris_sync_issues, "(kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL)",
                         name: "hris_sync_issues_names_a_unit_or_a_login"
  end
end
