# frozen_string_literal: true

# A confirmation voided because the next sync read too few leavings for the
# brake to hold: that sync wrote them by its ordinary rule, not the confirmation.
class AllowBelowBrakeVoidReasonOnHrisLeavingsConfirmations < ActiveRecord::Migration[8.1]
  NAME = "hris_leavings_confirmations_void_reason"

  def up
    remove_check_constraint :hris_leavings_confirmations, name: NAME
    add_check_constraint :hris_leavings_confirmations,
                         "void_reason IS NULL OR (outcome = 'voided' AND void_reason IN ('hold_changed', 'operator', 'below_brake'))",
                         name: NAME
  end

  def down
    execute "UPDATE hris_leavings_confirmations SET void_reason = 'hold_changed' WHERE void_reason = 'below_brake'"
    remove_check_constraint :hris_leavings_confirmations, name: NAME
    add_check_constraint :hris_leavings_confirmations,
                         "void_reason IS NULL OR (outcome = 'voided' AND void_reason IN ('hold_changed', 'operator'))",
                         name: NAME
  end
end
