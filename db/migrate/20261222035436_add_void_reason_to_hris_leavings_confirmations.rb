# frozen_string_literal: true

# Why a confirmation was voided: its hold changed or cleared, or an operator
# voided it from a console. Null on rows voided before this column, and on
# every row that isn't voided.
class AddVoidReasonToHrisLeavingsConfirmations < ActiveRecord::Migration[8.1]
  def change
    add_column :hris_leavings_confirmations, :void_reason, :string
    add_check_constraint :hris_leavings_confirmations,
                         "void_reason IS NULL OR (outcome = 'voided' AND void_reason IN ('hold_changed', 'operator'))",
                         name: "hris_leavings_confirmations_void_reason"
  end
end
