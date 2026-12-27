# frozen_string_literal: true

# The date of a leaving that withdrew a return, while the row counts from the
# leaving the return followed, so the forgetting dry run can warn about it.
class AddWithdrawingLeftOnToOrgLeavers < ActiveRecord::Migration[8.1]
  def change
    add_column :org_leavers, :withdrawing_left_on, :date
  end
end
