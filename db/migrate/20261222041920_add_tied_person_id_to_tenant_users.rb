# frozen_string_literal: true

# The person a membership with no person last stood for. No foreign key: a
# destroyed or erased person must still refuse the membership, not free it.
class AddTiedPersonIdToTenantUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :tenant_users, :tied_person_id, :uuid
    add_index :tenant_users, :tied_person_id, where: "tied_person_id IS NOT NULL"
  end
end
