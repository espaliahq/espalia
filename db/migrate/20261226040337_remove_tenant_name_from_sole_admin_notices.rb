# frozen_string_literal: true

# Only-admin notices read the organisation's name from its id when shown, so
# the name each stored beside that id goes, with its ActiveJob symbol key. A
# second run finds nothing to change. There is no down: the names cannot come
# back, and a release that reads them must not be deployed again.
class RemoveTenantNameFromSoleAdminNotices < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      UPDATE noticed_events
      SET params = CASE
        WHEN jsonb_typeof(params -> '_aj_symbol_keys') = 'array'
          THEN jsonb_set(params - 'tenant_name', '{_aj_symbol_keys}', (params -> '_aj_symbol_keys') - 'tenant_name')
        ELSE params - 'tenant_name'
      END
      WHERE type = 'SoleAdminNotifier' AND params ? 'tenant_name'
    SQL
  end

  def down; end
end
