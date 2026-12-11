# frozen_string_literal: true

# A leavings_held issue stands for the whole tenant while the absence brake
# holds its syncs, one row per tenant, and carries the brake's counts. Every
# other kind leaves counts null.
#
# Rolling back deletes the leavings_held rows, which nothing else reads. The
# next sync the brake holds records it again.
class AddLeavingsHeldToHrisSyncIssues < ActiveRecord::Migration[8.1]
  INDEX = "index_hris_sync_issues_one_leavings_held_per_tenant"

  def up
    add_column :hris_sync_issues, :counts, :jsonb
    add_index :hris_sync_issues, :tenant_id, unique: true, where: "kind = 'leavings_held'", name: INDEX
  end

  def down
    execute "DELETE FROM hris_sync_issues WHERE kind = 'leavings_held'"
    remove_index :hris_sync_issues, name: INDEX
    remove_column :hris_sync_issues, :counts
  end
end
