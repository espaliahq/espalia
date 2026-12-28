# frozen_string_literal: true

# A one_admin issue names no unit: it stands for the whole tenant while it
# has one admitted admin and other admitted members, one row per tenant, and
# names that admin's login, if any, so a new sole admin is told afresh. The
# unique index is what makes its alert go once: only the check whose insert
# wins sends it.
#
# Rolling back deletes the one_admin rows, which the old constraint refuses.
class AllowOneAdminHrisSyncIssues < ActiveRecord::Migration[8.1]
  NAME = "hris_sync_issues_names_what_its_kind_needs"

  def up
    remove_check_constraint :hris_sync_issues, name: NAME
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NAME
      CASE WHEN kind = 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      WHEN kind = 'one_admin' THEN unit_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
    add_index :hris_sync_issues, :tenant_id, unique: true, where: "kind = 'one_admin'",
                                             name: "index_hris_sync_issues_one_one_admin_per_tenant"
  end

  def down
    execute "DELETE FROM hris_sync_issues WHERE kind = 'one_admin'"
    remove_index :hris_sync_issues, name: "index_hris_sync_issues_one_one_admin_per_tenant"
    remove_check_constraint :hris_sync_issues, name: NAME
    add_check_constraint :hris_sync_issues, <<~SQL.squish, name: NAME
      CASE kind WHEN 'no_admin' THEN unit_id IS NULL AND user_id IS NULL
      ELSE (kind = 'login_address') = (unit_id IS NULL AND user_id IS NOT NULL) END
    SQL
  end
end
