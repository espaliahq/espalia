# frozen_string_literal: true

# Moved on by every HRIS settings save that turns the sync on or off or
# changes the account, so a sync can tell it began under older settings.
class AddHrisSettingsGenerationToTenants < ActiveRecord::Migration[8.1]
  def change
    add_column :tenants, :hris_settings_generation, :integer, null: false, default: 0
  end
end
