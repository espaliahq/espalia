# frozen_string_literal: true

# Two writes on two connections, each paused inside its transaction while the
# other starts. The test must commit what they read, so it runs without
# transactional tests and leaves the tenant to {#purge}: set @tenant, and
# skip the purge while @writers_unconfirmed is set. Any non-transactional
# teardown must delete Noticed rows as {#purge} does, events by their
# notifications' event_id and by tenant: they carry no tenant_id.
module TwoConnectionRace
  private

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
    if [ holder, waiter ].compact.map { stopped?(it) }.all?
      @writers_unconfirmed = false
    else
      flunk "a writer could not be confirmed stopped" unless $!
    end
  end

  # Like {#race}, but the first write stops partway, where the code it runs
  # calls {Midway.reached!} with +at+, rather than at its end. Two writes
  # that take the same locks in opposite orders deadlock only from there.
  #
  # @return [Array] each write's :committed, or its error message
  def race_midway(first:, second:, at:)
    @writers_unconfirmed = true
    reached, resume = Queue.new, Queue.new
    holder = in_thread do
      Thread.current.thread_variable_set(:midway, [ at, reached, resume ])
      first.call
    end
    reached.pop(timeout: 15) or flunk("the first write never reached its midway point: #{holder.join(1)&.value.inspect}")
    waiter = in_thread { second.call }
    wait_until_blocked(waiter, behind: holder.thread_variable_get(:backend_pid))
    resume << true
    [ holder, waiter ].map { |thread| thread.join(15) ? thread.value : flunk("a write never finished") }
  ensure
    resume << true
    if [ holder, waiter ].compact.map { stopped?(it) }.all?
      @writers_unconfirmed = false
    else
      flunk "a writer could not be confirmed stopped" unless $!
    end
  end

  # Where {#race_midway}'s first write stops. A test prepends a call to it
  # into the code it races; it does nothing on any other thread, or at a
  # point other than the one the race named.
  module Midway
    def self.reached!(point)
      at, reached, resume = Thread.current.thread_variable_get(:midway)
      return unless at == point

      Thread.current.thread_variable_set(:midway, nil)
      reached << true
      resume.pop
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
  # terminate leaves the writer unconfirmed even once the kill ends it. The
  # timeout makes true mean the backend has gone, its locks with it; a backend
  # already gone has no row.
  def terminate(pid)
    return true unless pid

    sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE pid = ?", pid ])
    ActiveRecord::Base.connection.select_value(sql) != false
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
  # events, the users its accounts made and their notifications. Foreign keys are ignored while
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
      notifications = Noticed::Notification.where(recipient_type: "User", recipient_id: user_ids)
      event_ids = notifications.pluck(:event_id)
      notifications.delete_all
      Noticed::Event.where(id: event_ids).or(Noticed::Event.where("params->>'tenant_id' = ?", tenant.id)).delete_all
      User.where(id: user_ids).delete_all
      Tenant.where(id: tenant.id).delete_all
    end
  end
end
