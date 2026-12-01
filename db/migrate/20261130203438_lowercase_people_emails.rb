# frozen_string_literal: true

# Stores every person's address in lower case, and holds each address to one
# person per tenant whatever its case. Refuses while two people in a tenant
# hold one address in different case: an operator merges or forgets one of
# each pair first. The count it prints names no one.
class LowercasePeopleEmails < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  INDEX = "index_people_on_tenant_id_and_lower_email"

  def up
    transaction do
      pairs = select_value(<<~SQL.squish)
        SELECT count(*) FROM (
          SELECT 1 FROM people WHERE email IS NOT NULL
          GROUP BY tenant_id, lower(btrim(email)) HAVING count(*) > 1
        ) pairs
      SQL
      if pairs.to_i.positive?
        raise ActiveRecord::MigrationError,
              "#{pairs} address(es) are held by more than one person in a tenant, in different case. " \
              "Merge or forget one of each pair, then run this again."
      end

      execute "UPDATE people SET email = lower(btrim(email)) WHERE email IS DISTINCT FROM lower(btrim(email))"
    end

    remove_index :people, name: INDEX, algorithm: :concurrently if invalid_index?
    add_index :people, "tenant_id, lower(email)", unique: true, name: INDEX, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :people, name: INDEX, algorithm: :concurrently, if_exists: true
  end

  private

  # A concurrent build that failed leaves an invalid index of this name behind.
  def invalid_index?
    select_value(<<~SQL.squish)
      SELECT NOT indisvalid FROM pg_index WHERE indexrelid = to_regclass('#{INDEX}')
    SQL
  end
end
