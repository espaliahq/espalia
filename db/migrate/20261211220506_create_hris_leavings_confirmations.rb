# frozen_string_literal: true

# An admin's word that one held sync may mark its people as left. A row is
# kept after the sync settles it, so who let leavings through, and which run
# wrote them, can be answered later.
class CreateHrisLeavingsConfirmations < ActiveRecord::Migration[8.1]
  def change
    create_table :hris_leavings_confirmations, id: :uuid, default: nil do |t|
      t.uuid :tenant_id, null: false, index: true
      # The leavings_held row it answers; no foreign key, as that row is deleted once the hold clears.
      t.uuid :hold_id, null: false
      t.string :provider, null: false
      t.jsonb :counts, null: false
      t.string :people_digest, null: false
      t.date :hold_first_seen_on, null: false
      t.uuid :confirmed_by_user_id, null: false
      t.datetime :confirmed_at, null: false
      t.string :outcome, null: false, default: "pending"
      # Each run that set out to let these leavings through: its correlation id and when, in order.
      t.jsonb :attempts, null: false, default: []
      t.datetime :settled_at
      t.jsonb :settled_counts
      t.string :settled_correlation_id
      t.timestamps
    end
    add_index :hris_leavings_confirmations, :tenant_id, unique: true, where: "outcome = 'pending'",
                                                         name: "index_hris_leavings_confirmations_one_pending_per_tenant"
    add_check_constraint :hris_leavings_confirmations, "outcome IN ('pending', 'applied', 'attempted', 'voided')",
                         name: "hris_leavings_confirmations_outcome"
    add_check_constraint :hris_leavings_confirmations, "(outcome = 'pending') = (settled_at IS NULL)",
                         name: "hris_leavings_confirmations_settled_unless_pending"
    add_check_constraint :hris_leavings_confirmations,
                         "outcome <> 'applied' OR (settled_correlation_id IS NOT NULL AND settled_counts IS NOT NULL)",
                         name: "hris_leavings_confirmations_applied_names_its_run"
  end
end
