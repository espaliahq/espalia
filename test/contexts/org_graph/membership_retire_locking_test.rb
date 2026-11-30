# frozen_string_literal: true

require "test_helper"

# A retire and a membership write in the same unit, on two connections, each
# paused inside its transaction while the other starts. The graph must be
# committed for the other connection to read it.
class OrgGraph::MembershipRetireLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture

  self.use_transactional_tests = false

  SYSTEM = OrgGraph::Authorization::SYSTEM
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make an add wait for a retire holding the lock, then refuse it" do
    retire, add = race(first: -> { retire_platform }, second: -> { add_ezra })

    assert_equal :committed, retire
    assert_equal "Unit is retired", add
    assert_not ezra_in_platform?
  end

  should "make a retire wait for an add holding its locks, then end the new membership" do
    add, retire = race(first: -> { add_ezra }, second: -> { retire_platform })

    assert_equal [ :committed, :committed ], [ add, retire ]
    assert_not ezra_in_platform?
    assert ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@org[:platform]).retired? }
  end

  should "make a membership confirmation wait for a retire holding the lock, then refuse it as retired" do
    retire, confirm = race(first: -> { retire_platform }, second: -> { confirm_ada })

    assert_equal :committed, retire
    assert_equal "Unit is retired", confirm
  end

  private

  def retire_platform = OrgGraph::StructureCommandHandler.new(actor: SYSTEM).retire_unit(@org[:platform], effective_on: "2026-02-01")
  def add_ezra = OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@org[:ezra].id, @org[:platform], **ESPALIA)

  def confirm_ada
    OrgGraph::CommandHandler.new(actor: SYSTEM).confirm_fact(@org[:ada].id, "membership", unit_id: @org[:platform],
                                                              confirmed_by_id: @org[:brook].id, effective_on: "2026-02-01")
  end

  def ezra_in_platform?
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::Repository.new.load_person(@org[:ezra].id).membership_provider(@org[:platform]).present?
    end
  end

  # Starts the first write and holds its transaction open once the write is
  # done, starts the second, waits until Postgres shows the second blocked on
  # the first, then lets the first commit. A deadlock would fail one of them.
  #
  # @return [Array] each write's :committed, or its error message
  def race(first:, second:)
    @writers_unconfirmed = true
    written, release = Queue.new, Queue.new
    holder = in_thread { first.call.tap { written << backend_pid; release.pop } }
    holder_pid = written.pop(timeout: 15) or flunk("the first write never finished: #{holder.join(1)&.value.inspect}")
    waiter = in_thread { second.call }
    wait_until_blocked(waiter, behind: holder_pid)
    release << true
    [ holder, waiter ].map { |thread| thread.join(15) ? thread.value : flunk("a write never finished") }
  ensure
    # Teardown purges only once both are known to have stopped, so a raise
    # in here leaves the tenant's rows behind instead.
    release << true
    if [ holder, waiter ].compact.all? { stopped?(it) }
      @writers_unconfirmed = false
    else
      flunk "a writer could not be confirmed stopped" unless $!
    end
  end

  # A kill alone may not end a writer stuck in a statement, so its backend
  # is ended first.
  def stopped?(thread)
    return true if ended { thread.join(15) }

    terminated = terminate(thread.thread_variable_get(:backend_pid))
    ended { thread.kill.join(5) } && terminated
  end

  # A dead thread can leave its backend holding the transaction, so a failed
  # terminate leaves the writer unconfirmed even once the kill ends it.
  def terminate(pid)
    ActiveRecord::Base.connection.select_value(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_terminate_backend(?)", pid ])) if pid
    true
  rescue StandardError
    false
  end

  # A join that raises means the thread ended raising; the body already
  # reported its error.
  def ended
    yield
  rescue StandardError
    true
  end

  def in_thread
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Thread.current.thread_variable_set(:backend_pid, connection.select_value("SELECT pg_backend_pid()"))
        ActsAsTenant.with_tenant(@tenant) do
          connection.transaction do
            connection.execute("SET LOCAL lock_timeout = '10s'")
            yield
          end
        end
      end
      :committed
    rescue RuntimeError => e
      e.message
    end
  end

  def backend_pid = ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")

  def wait_until_blocked(waiter, behind:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      flunk "the second write went ahead without waiting: #{waiter.value.inspect}" unless waiter.alive?
      blockers = ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_values("SELECT pg_blocking_pids(pid)::text FROM pg_stat_activity") }
      return if blockers.any? { it.delete("{}").split(",").map(&:to_i).include?(behind) }

      sleep 0.05
    end
    flunk "the second write never waited on the first"
  end

  # Deletes what the test committed: every row the tenant owns, its streams'
  # events, and the users its accounts made. Foreign keys are ignored while
  # it runs, as the rows go in no particular order.
  def purge(tenant)
    connection = ActiveRecord::Base.connection
    user_ids = TenantUser.unscoped.where(tenant_id: tenant.id).pluck(:user_id)
    connection.transaction do
      connection.execute("SET LOCAL session_replication_role = replica")
      connection.tables.each do |table|
        next unless connection.column_exists?(table, :tenant_id)

        connection.execute(ActiveRecord::Base.sanitize_sql_array([ "DELETE FROM #{connection.quote_table_name(table)} WHERE tenant_id = ?", tenant.id ]))
      end
      events = ActiveRecord::Base.sanitize_sql_array([ "SELECT event_id FROM event_store_events_in_streams WHERE stream LIKE ?", "tenant-#{tenant.id}/%" ])
      connection.execute("DELETE FROM event_store_events WHERE event_id IN (#{events})")
      connection.execute("DELETE FROM event_store_events_in_streams WHERE event_id NOT IN (SELECT event_id FROM event_store_events)")
      User.where(id: user_ids).delete_all
      Tenant.where(id: tenant.id).delete_all
    end
  end
end
