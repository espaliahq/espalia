# frozen_string_literal: true

require "test_helper"

class TenantStreams::RepositoryHoldTest < ActiveSupport::TestCase
  setup { @tenant = create(:tenant) }

  teardown { @other&.disconnect! }

  should "take the lock reading_locked takes, so another connection can't take it meanwhile" do
    held = advisory_locks { in_transaction { ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.hold } } }

    assert_equal 1, held.size
    assert_not free_elsewhere?(held.first)

    read = advisory_locks { in_transaction { ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.reading_locked { nil } } } }

    assert_equal read, held
  end

  should "refuse to take the lock outside a transaction" do
    assert_raises(TenantStreams::Repository::NoTransaction) { ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.hold } }
  end

  private

  # A transaction of its own, held open until the test's own ends, as a
  # caller's would be.
  def in_transaction(&) = ActiveRecord::Base.transaction(joinable: true, &)

  def advisory_locks(&)
    locks = []
    counter = ->(*, payload) { locks << payload[:sql] if payload[:sql].include?("pg_advisory_xact_lock") }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &)
    locks
  end

  def free_elsewhere?(statement)
    @other = ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.new(ActiveRecord::Base.connection_db_config.configuration_hash)
    taken = @other.select_value(statement.sub("pg_advisory_xact_lock", "pg_try_advisory_lock"))
    @other.select_value(statement.sub("pg_advisory_xact_lock", "pg_advisory_unlock")) if taken
    taken
  end
end
