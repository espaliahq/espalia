# frozen_string_literal: true

# The only-admin notice reads its organisation's name when shown, so the
# notices already stored drop the name they kept. There is no down: the name
# isn't kept anywhere to put back, and the notice reads it without it.
class RemoveTenantNameFromSoleAdminNotices < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      UPDATE noticed_events
      SET params = CASE
        WHEN params ? '_aj_symbol_keys' THEN jsonb_set(
          params - 'tenant_name', '{_aj_symbol_keys}',
          COALESCE((SELECT jsonb_agg(key) FROM jsonb_array_elements(params -> '_aj_symbol_keys') AS key
                    WHERE key <> '"tenant_name"'::jsonb), '[]'::jsonb))
        ELSE params - 'tenant_name'
      END
      WHERE type = 'SoleAdminNotifier' AND params ? 'tenant_name'
    SQL
  end

  def down; end
end
