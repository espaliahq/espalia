# frozen_string_literal: true

# A keyed digest of the HRIS account a confirmation was given under, so a sync
# under any other account voids it, even one an older release saved.
class AddConnectionDigestToHrisLeavingsConfirmations < ActiveRecord::Migration[8.1]
  def change
    add_column :hris_leavings_confirmations, :connection_digest, :string
  end
end
