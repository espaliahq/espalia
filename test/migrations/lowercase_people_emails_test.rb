# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261130203438_lowercase_people_emails")

# Builds its index concurrently, which can't run inside a test's transaction.
class LowercasePeopleEmailsTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  setup do
    @tenant = create(:tenant)
    migrate(:down)
  end

  teardown do
    next unless @tenant

    Person.unscoped.where(tenant_id: @tenant.id).delete_all
    migrate(:up)
    linked = Tenant.sanitize_sql_array([ "stream LIKE ?", "tenant-#{@tenant.id}/%" ])
    event_ids = Tenant.connection.select_values("SELECT event_id FROM event_store_events_in_streams WHERE #{linked}")
    Tenant.connection.execute("DELETE FROM event_store_events_in_streams WHERE #{linked}")
    Tenant.connection.execute(Tenant.sanitize_sql_array([ "DELETE FROM event_store_events WHERE event_id IN (?)", event_ids ])) if event_ids.any?
    TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
    @tenant.delete
  end

  should "store each address in lower case" do
    person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    store_raw(person, " Ada.Lovelace@Example.com ")

    migrate(:up)

    assert_equal "ada.lovelace@example.com", person.reload.email
  end

  should "hold an address to one person per tenant whatever its case" do
    migrate(:up)
    ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "ada@example.com") }
    other = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "grace@example.com") }

    assert_raises(ActiveRecord::RecordNotUnique) { store_raw(other, "ADA@example.com") }
  end

  should "refuse, naming no one, while two people in a tenant hold one address in different case" do
    first, second = ActsAsTenant.with_tenant(@tenant) { create_list(:person, 2, tenant: @tenant) }
    store_raw(first, "ada@example.com")
    store_raw(second, "Ada@example.com")

    error = assert_raises(ActiveRecord::MigrationError) { migrate(:up) }

    assert_match "1 address(es)", error.message
    assert_no_match "ada", error.message.downcase
    assert_equal "Ada@example.com", Person.unscoped.where(id: second.id).pick(Arel.sql("email"))
  end

  should "build its index again when a failed build left it invalid" do
    migrate(:up)
    index_validity(false)

    migrate(:up)

    assert index_validity
  end

  private

  def index_validity(set = nil)
    index = "to_regclass('#{LowercasePeopleEmails::INDEX}')"
    Person.connection.execute("UPDATE pg_index SET indisvalid = #{set} WHERE indexrelid = #{index}") unless set.nil?
    Person.connection.select_value("SELECT indisvalid FROM pg_index WHERE indexrelid = #{index}")
  end

  # Writes past the model's normalisation, as rows stored before it did.
  def store_raw(person, email)
    Person.connection.execute(Person.sanitize_sql_array([ "UPDATE people SET email = ? WHERE id = ?", email, person.id ]))
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { LowercasePeopleEmails.new.migrate(direction) }
  end
end
