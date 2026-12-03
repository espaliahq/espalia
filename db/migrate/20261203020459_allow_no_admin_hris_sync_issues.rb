# frozen_string_literal: true

# A no_admin issue names neither a unit nor a login: it stands for the whole
# tenant while it has members and no admitted admin, one row per tenant.
#
# Rolling back deletes the no_admin rows, which the old constraint refuses.
# The next sync, sweep or role change records any that still stands.
class AllowNoAdminHrisSyncIssues < ActiveRecord::Migration[8.1]
  OLD = "hris_sync_issues_names_a_unit_or_a_login"
  NEW = "hris_sync_issues_names_what_its_kind_needs"

  def up
    remove_check_constraint :hris_sync_issues, name: OLD
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NEW
      CASE kind WHEN 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
    add_index :hris_sync_issues, :tenant_id, unique: true, where: "kind = 'no_admin'",
                                             name: "index_hris_sync_issues_one_no_admin_per_tenant"
  end

  def down
    execute "DELETE FROM hris_sync_issues WHERE kind = 'no_admin'"
    remove_index :hris_sync_issues, name: "index_hris_sync_issues_one_no_admin_per_tenant"
    remove_check_constraint :hris_sync_issues, name: NEW
    add_check_constraint :hris_sync_issues, "(kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL)", name: OLD
  end
end
