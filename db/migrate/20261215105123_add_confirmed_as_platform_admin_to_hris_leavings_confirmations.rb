# frozen_string_literal: true

# Whether the confirmer gave it as a platform admin with no membership here, so
# the tenant reads "A platform admin" rather than a name it never held.
class AddConfirmedAsPlatformAdminToHrisLeavingsConfirmations < ActiveRecord::Migration[8.1]
  def change
    add_column :hris_leavings_confirmations, :confirmed_as_platform_admin, :boolean, null: false, default: false
  end
end
