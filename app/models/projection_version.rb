# frozen_string_literal: true

require "zlib"

# Records the last `CODE_VERSION` at which each replayable projection was
# globally rebuilt. The predeploy guard (`events:projections:verify`) compares
# this against the projection class's current `CODE_VERSION` constant to fail
# deploys that ship new projection logic without a rebuild.
#
# Global (not tenant-scoped) — `name` is the natural primary key.
#
# See:
#   * [docs/runbooks/projection-rebuild.md](docs/runbooks/projection-rebuild.md)
#   * [docs/guidelines/event-sourcing.md](docs/guidelines/event-sourcing.md)
#
class ProjectionVersion < ApplicationRecord
  # A write refused by {.unless_rebuilding}. Operations show its message.
  class Rebuilding < StandardError
    def initialize(message = nil) = super(message || "The Org Graph is being rebuilt; try again in a minute.")
  end

  self.primary_key = :name

  validates :name,    presence: true
  validates :version, presence: true, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  # Records that `projection_class` has been rebuilt at its current
  # `CODE_VERSION`. Idempotent.
  #
  # @param projection_class [Class] a class declaring `PROJECTION_NAME` and
  #   `CODE_VERSION` constants
  # @return [ProjectionVersion]
  def self.stamp!(projection_class)
    upsert(
      { name: projection_class::PROJECTION_NAME, version: projection_class::CODE_VERSION, applied_at: Time.current },
      unique_by: :name
    )
    find(projection_class::PROJECTION_NAME)
  end

  # Raised when an operation gives up waiting for a projection's lock. Nothing
  # is stamped, and the message names anything already reset or rebuilt.
  class LockUnavailable < StandardError; end

  # Reported, never raised, when an unlock finds its lock already gone, as
  # after a reconnect: the guard it stood for was lost while its block ran.
  class LockLost < StandardError; end

  # Reported when a connection goes back to the pool while a hold or a
  # transaction runs on it. It keeps its locks, so the hold keeps them too.
  class CheckedInMidHold < StandardError; end

  # The session-level locks a connection holds through {.take_session_locks},
  # whether it is to be thrown away once it holds none, how many holds run on
  # it ({.holding}), and whether a release of it waits for them to end
  # ({.keep_for_hold?}). It lives on the connection, so it goes with it. A
  # connection checked in straight to the pool mid-hold can change threads,
  # so two threads can change it.
  SessionLocks = Struct.new(:held, :doomed, :running, :mutex, :release_waiting) do
    # @yieldparam locks [SessionLocks]
    # @return [Object] the block's value
    def change(&) = mutex.synchronize { yield self }
  end

  # How long an operation keeps trying for a projection's lock, and the
  # longest pause between tries.
  REBUILD_WAIT = 10.minutes
  REBUILD_BACKOFF_CAP = 5.seconds

  # Serialises every operation that reads or writes a projection's stamp — a
  # rebuild (reset, replay, restamp), the predeploy stale check that decides
  # whether to rebuild, and a Path B promotion — on one session-level
  # Postgres advisory lock per projection. Without it a promotion landing
  # between a rebuild's stale check and its final `stamp!` is silently
  # overwritten by the lower version. Session-level (not transactional) so a
  # multi-minute replay is not wrapped in one transaction; the lock is
  # reentrant within a session, so a task may take it around a nested one.
  #
  # Tries for the lock rather than queueing for it: Postgres makes a later
  # shared request wait behind a queued exclusive one, so a queued rebuild
  # would refuse every {.unless_rebuilding} write for as long as it waited.
  #
  # @param name [String] a `PROJECTION_NAME`
  # @param tenant [Tenant, nil] the tenant the operation is for, named if it gives up
  # @yield while the lock is held
  # @return [Object] the block's value
  # @raise [LockUnavailable] when the lock stays held for {.rebuild_wait}
  def self.with_operation_lock(name, tenant: nil)
    holding(shared: false) do |held, adapter|
      key = lock_key(name)
      acquire_exclusive!(key, name:, tenant:, adapter:)
      held << key
      yield
    end
  end

  # {.with_operation_lock} on several projections at once, taken in name
  # order, so two callers that each take several cannot deadlock.
  #
  # @param names [Array<String>]
  # @param tenant [Tenant, nil]
  # @yield while every lock is held
  # @return [Object] the block's value
  def self.with_operation_locks(names, tenant: nil, &block)
    names.sort.reverse.reduce(block) { |inner, name| -> { with_operation_lock(name, tenant:, &inner) } }.call
  end

  # @return [ActiveSupport::Duration]
  def self.rebuild_wait = REBUILD_WAIT

  def self.acquire_exclusive!(key, name:, tenant:, adapter:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + rebuild_wait.to_f
    pause = 0.05
    until take_session_locks(key, shared: false, wait: false, adapter:).first
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if remaining <= 0
        raise LockUnavailable, "Could not lock #{name} for #{tenant ? "tenant #{tenant.id}" : 'every tenant'} " \
                               "within #{rebuild_wait.inspect}: another rebuild or a write holds it. " \
                               "Nothing was reset or stamped. Run it again once that finishes."
      end

      sleep([ pause, remaining ].min)
      pause = [ pause * 2, REBUILD_BACKOFF_CAP.to_f ].min
    end
  end
  private_class_method :acquire_exclusive!

  # How long a per-stream rebuild tries for one stream's lock. A write to the
  # stream holds it only while that write runs.
  STREAM_WAIT = 30.seconds
  TENANT_PREFIX = %r{\A[^/]+}
  STREAM_BACKOFF_CAP = 1.second

  # Shares a stream's rebuild lock, and its tenant's, while a write appends
  # to the stream and its synchronous projections apply the events, or
  # refuses the write while a rebuild holds either: a per-stream rebuild
  # holds the stream's, a tenant's global replay the tenant's. It never
  # waits, so it joins no lock order. Inside a transaction the locks last
  # until that ends, as an append becomes visible only then.
  #
  # @param stream [String] the stream's full name, which starts with its tenant
  # @param what [String] what the stream holds, as the refusal names it
  # @yield while no rebuild of the stream can run
  # @return [Object] the block's value
  # @raise [Rebuilding] when a rebuild holds the stream or its tenant
  def self.writing_stream(stream, what:)
    holding(until_transaction_ends: true) do |held, adapter|
      keys = [ tenant_streams_lock_key(stream[TENANT_PREFIX]), stream_lock_key(stream) ]
      session = !in_real_transaction?(adapter)
      taken = session ? take_session_locks(*keys, wait: false, adapter:) : take_xact_locks(keys, adapter)
      held.concat(keys.zip(taken).filter_map { |key, ok| key if ok && session })
      raise Rebuilding, "#{what} is being rebuilt; try again in a minute." unless taken.all?

      yield
    end
  end

  # Holds every stream's rebuild lock of a tenant exclusively while the block
  # runs, trying for {.rebuild_wait}, so writes to them refuse while a global
  # replay rebuilds the tenant. A session lock, as the replay's own-reset
  # projections each commit before its one transaction begins.
  #
  # @param tenant [Tenant]
  # @yield while no write to the tenant's streams can run
  # @return [Object] the block's value
  # @raise [LockUnavailable] when writes hold it throughout
  def self.with_tenant_streams_locked(tenant)
    holding(shared: false) do |held, adapter|
      key = tenant_streams_lock_key(EventStreamNaming.org_structure_stream(tenant:)[TENANT_PREFIX])
      try_until(rebuild_wait, REBUILD_BACKOFF_CAP) { take_session_locks(key, shared: false, wait: false, adapter:).first } or
        raise LockUnavailable, "Could not lock tenant #{tenant.id}'s streams within #{rebuild_wait.inspect}: " \
                               "writes to them kept running. Nothing was reset or stamped. Run it again."
      held << key
      yield
    end
  end

  # Takes a stream's rebuild lock exclusively until the current transaction
  # ends, trying for {.stream_wait}. Call it inside the transaction that
  # resets and replays the stream.
  #
  # @param stream [String]
  # @param name [String] the projection being rebuilt
  # @param tenant [Tenant]
  # @raise [LockUnavailable] when a write holds the stream throughout
  def self.lock_stream_for_rebuild!(stream, name:, tenant:)
    key = stream_lock_key(stream)
    try_until(stream_wait, STREAM_BACKOFF_CAP) { advisory("pg_try_advisory_xact_lock", key) } or
      raise LockUnavailable, "Could not lock stream #{stream} to rebuild #{name} for tenant #{tenant.id} " \
                             "within #{stream_wait.inspect}: a write to it is still running. Streams already " \
                             "rebuilt keep their new rows, the rest their old, and the stamp is unchanged. " \
                             "Run the rebuild again."
  end

  def self.try_until(wait, backoff_cap)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait.to_f
    pause = 0.05
    until yield
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false if remaining <= 0

      sleep([ pause, remaining ].min)
      pause = [ pause * 2, backoff_cap.to_f ].min
    end
    true
  end
  private_class_method :try_until

  # @return [ActiveSupport::Duration]
  def self.stream_wait = STREAM_WAIT

  # 64 bits, as a tenant may hold hundreds of thousands of streams, and two
  # sharing a key would refuse each other's writes.
  #
  # @param stream [String]
  # @return [Integer]
  def self.stream_lock_key(stream) = wide_key("projection_streams:#{stream}")

  # @param prefix [String] a tenant's stream prefix, such as "tenant-<id>"
  # @return [Integer]
  def self.tenant_streams_lock_key(prefix) = wide_key("projection_tenant_streams:#{prefix}")

  def self.wide_key(text) = Digest::SHA256.digest(text).unpack1("q>")
  private_class_method :wide_key

  # Runs a write that plans from these projections' tables, unless one of
  # them is being rebuilt. A rebuild holds {.with_operation_lock} from its
  # first reset to its final stamp, so its tables are empty or half replayed
  # throughout; a write that read them then would decide from a wrong list.
  # Shares the same key, so the write refuses at once, and a rebuild that
  # starts meanwhile waits for it to finish. Inside a transaction the locks
  # last until it ends, as a rebuild that starts before the commit would
  # replay without the write.
  #
  # @param names [Array<String>] `PROJECTION_NAME`s
  # @param message [String, nil] what the refusal tells the person
  # @yield while no rebuild can start
  # @return [Object] the block's value
  # @raise [Rebuilding] when a rebuild holds any of them
  def self.unless_rebuilding(*names, message: nil, &)
    return unless_rebuilding_until_commit(names, message, &) if in_real_transaction?

    holding(until_transaction_ends: true) do |held, adapter|
      names.each do |name|
        key = lock_key(name)
        raise Rebuilding, message unless take_session_locks(key, wait: false, adapter:).first

        held << key
      end
      yield
    end
  end

  # Postgres frees a transaction's own locks when it ends, which no failing
  # commit callback can skip.
  def self.unless_rebuilding_until_commit(names, message)
    names.each { |name| raise Rebuilding, message unless advisory("pg_try_advisory_xact_lock_shared", lock_key(name)) }
    yield
  end
  private_class_method :unless_rebuilding_until_commit

  # A savepoint's lock passes to the transaction around it. A test's own
  # transaction, the one Rails won't let a write join, never commits, so a lock
  # under it would outlive the write. Rails lists open transactions nowhere
  # public.
  def self.in_real_transaction?(adapter = connection)
    transactions = adapter.transaction_manager.instance_variable_get(:@stack)
    transactions.any? && transactions.all?(&:joinable?)
  end
  private_class_method :in_real_transaction?

  # A savepoint's rollback callbacks run inside the transaction around it,
  # where an unlock that fails aborts the caller's transaction.
  def self.outermost_joinable_transaction(adapter)
    adapter.transaction_manager.instance_variable_get(:@stack).drop_while { !it.joinable? }.first
  end
  private_class_method :outermost_joinable_transaction

  # Under a test's own transaction, or none, the locks go when the outermost
  # transaction a write can join ends, or at once.
  def self.release_when_transaction_ends(keys, adapter: nil)
    adapter ||= connection
    transaction = outermost_joinable_transaction(adapter)
    return release_session_locks(keys, adapter:) unless transaction

    transaction.after_commit { release_session_locks(keys, adapter:) }
    transaction.after_rollback { release_session_locks(keys, adapter:) }
  rescue ActiveRecord::ConnectionNotEstablished => e
    Rails.error.report(e, handled: true, context: { projection_lock: keys })
  end
  private_class_method :release_when_transaction_ends

  def self.take_xact_locks(keys, adapter)
    sql = sanitize_sql_array([ "SELECT #{keys.map { 'pg_try_advisory_xact_lock_shared(?)' }.join(', ')}", *keys ])
    adapter.uncached { adapter.select_rows(sql).first }
  end
  private_class_method :take_xact_locks

  # What every hold keeps, with or without a lock of its own:
  # 1. Only one thread leases a connection while any hold on it runs, and only that thread runs SQL for the holds; a test's pinned connection counts as that thread's.
  # 2. A release of that connection waits until no hold on it runs.
  # 3. When the count of holds on a connection reaches zero, every session lock they took goes: unlocked on it if the thread still owns it with no transaction open, at the end of the outermost transaction a write can join if one is, or by closing it if the thread lost it.
  # 4. A connection the pool counts idle never carries a session lock, and no outer hold's lock goes while its block runs.
  #
  # Runs a block that holds session-level locks, counting it as running on
  # the connection until its locks are let go. While it runs, a release of
  # the thread's connection waits for it ({.keep_for_hold?}), and the last
  # hold to end makes that release, unless a transaction is still open on
  # it. The block takes each lock on the
  # connection it is given, and adds the key to the array; they are let go on
  # that connection, as the hold ends or as the transaction a write can join
  # ends. On that path the count drops first, and until the transaction ends
  # its being open is what keeps the locks at a checkin.
  #
  # @param shared [Boolean]
  # @param until_transaction_ends [Boolean]
  # @yieldparam held [Array<Integer>]
  # @yieldparam adapter [ActiveRecord::ConnectionAdapters::AbstractAdapter]
  # @return [Object] the block's value
  def self.holding(shared: true, until_transaction_ends: false)
    adapter = connection
    locks = session_locks(adapter)
    counted = false
    # An interrupt waits until the count and its mark agree; the block and the release stay interruptible.
    Thread.handle_interrupt(Object => :never) do
      locks.change do
        it.running += 1
        counted = true
      end
    end
    held = []
    yield held, adapter
  ensure
    begin
      if held&.any? && owned_here?(adapter)
        if until_transaction_ends
          release_when_transaction_ends(held, adapter:)
        else
          release_session_locks(held, shared:, adapter:)
        end
      end
    ensure
      # Lowered only after the release, so a checkin between the two finds a hold, not a leak.
      waiting = Thread.handle_interrupt(Object => :never) { locks.change { it.running -= 1 } if counted }
      end_of_holds(adapter) if waiting&.zero?
    end
  end

  # Whether a release of the thread's connection waits for the holds on it,
  # marking it for {.holding} to make once the last ends. Another thread could
  # check the connection out of the pool mid-hold, and Postgres would grant
  # it the hold's locks, as a session's locks are re-entrant. Called by
  # `ProjectionSessionLocks::KeepsHeldConnection`.
  #
  # @param adapter [ActiveRecord::ConnectionAdapters::AbstractAdapter]
  # @return [Boolean]
  def self.keep_for_hold?(adapter)
    # A pinned connection's checkin does nothing, so there is nothing to wait for.
    return false if adapter.pinned

    session_locks(adapter).change { it.running.positive? && (it.release_waiting = true) }
  end

  def self.release_held_back(adapter)
    waiting = session_locks(adapter).change do |locks|
      locks.release_waiting.tap { locks.release_waiting = false }
    end
    # Inside a transaction the thread keeps it, as another thread would take it mid-transaction.
    return unless waiting && owned_here?(adapter) && !adapter.transaction_open? && adapter.pool.active_connection.equal?(adapter)

    adapter.pool.release_connection
  end
  private_class_method :release_held_back

  # A test's pinned connection serves every thread, such as a system test's
  # server, while its owner stays the test's thread.
  def self.owned_here?(adapter) = adapter.pinned || adapter.owner == ActiveSupport::IsolatedExecutionState.context
  private_class_method :owned_here?

  # Rule 3 of {.holding}, for every hold whatever it took.
  def self.end_of_holds(adapter)
    owned_here?(adapter) ? release_held_back(adapter) : leave_to_next_checkin(adapter)
  end
  private_class_method :end_of_holds

  # Holds whose connection went back to the pool mid-hold run nothing on it,
  # as another thread may be using it. Still idle in the pool once the last
  # of them ends, it comes out and closes, so no thread takes it with their
  # locks. Taken, it is marked, and its next checkin closes it. A
  # transaction still open on it waits to end first, as closing would roll
  # back work its caller will go on to commit.
  def self.leave_to_next_checkin(adapter)
    marked = session_locks(adapter).change { it.doomed ||= it.held.positive? }
    return unless marked
    return close_when_transaction_ends(adapter) if adapter.transaction_open?

    pool = adapter.pool
    idle = pool.synchronize do
      next false if adapter.in_use? || !pool.connections.include?(adapter)

      pool.remove(adapter)
      true
    end
    return unless idle

    adapter.disconnect!
    session_locks(adapter).change do
      it.held = 0
      it.doomed = false
    end
  end
  private_class_method :leave_to_next_checkin

  def self.close_when_transaction_ends(adapter)
    transaction = outermost_joinable_transaction(adapter) || adapter.current_transaction
    transaction.after_commit { leave_to_next_checkin(adapter) }
    transaction.after_rollback { leave_to_next_checkin(adapter) }
  end
  private_class_method :close_when_transaction_ends

  # Takes session-level advisory locks, counting each one taken on the
  # connection. Every session-level lock the app takes goes through here, so
  # {.release_session_locks} knows when a connection holds no other.
  #
  # @param keys [Array<Integer>]
  # @param shared [Boolean]
  # @param wait [Boolean] whether to wait for each lock rather than try once
  # @param adapter [ActiveRecord::ConnectionAdapters::AbstractAdapter, nil]
  #   the hold's connection; the thread's own when nil
  # @return [Array<Boolean>] whether each lock was taken
  def self.take_session_locks(*keys, shared: true, wait: true, adapter: nil)
    adapter ||= connection
    function = "pg_#{'try_' unless wait}advisory_lock#{'_shared' if shared}"
    granted = []
    keys.map do |key|
      taken = advisory(function, key, adapter:)
      taken = true if wait
      next false unless taken

      session_locks(adapter).change { it.held += 1 }
      granted << key
      true
    end
  rescue StandardError => e
    let_go_after_failed_take(granted, shared:, error: e, adapter:)
    raise e
  end

  # A session lock outlives the statement that failed after it was granted,
  # so the keys already taken go before the failure reaches the caller.
  def self.let_go_after_failed_take(granted, shared:, error:, adapter:)
    release_session_locks(granted, shared:, adapter:) if granted&.any?
  rescue StandardError => cleanup
    Rails.error.report(cleanup, handled: true, context: { projection_lock: granted, while_raising: error.class.name })
  end
  private_class_method :let_go_after_failed_take

  # Lets go of session-level locks taken through {.take_session_locks}. Each
  # is let go, or goes with its connection, and an outer guard is never let go
  # while its block runs. A hold lets go on the connection it started on.
  # Without one the thread's own connection is used, and a thread that has
  # lost it leaves the count and the mark on a connection this code no
  # longer sees.
  #
  # A failed statement aborts the transaction around it, and an aborted
  # transaction runs nothing more, an unlock included, until it ends. A
  # caller that rescues the failure ends it with COMMIT, which Postgres runs
  # as a rollback, so inside a transaction the unlock runs once more as it
  # ends. The retry is kept on the connection's transaction: Rails' public
  # one runs a callback at once when no write can join it. An unlock that
  # fails with no transaction open, or fails again, is reported once and its
  # connection marked. A marked connection is thrown away, which lets go of
  # every lock it held, once it holds no other and no transaction is open.
  # Until then its outer guards keep their locks. A failed unlock is
  # reported, never raised, even on a thread with no connection left, so a
  # caller's own failure is the one it sees.
  #
  # @param keys [Array<Integer>]
  # @param shared [Boolean]
  # @param adapter [ActiveRecord::ConnectionAdapters::AbstractAdapter, nil]
  #   the connection the locks were taken on; the thread's own when nil
  # @return [void]
  def self.release_session_locks(keys, shared: true, again: true, adapter: nil)
    function = "pg_advisory_unlock#{'_shared' if shared}"
    keys.each_with_index do |key, index|
      adapter ||= connection
      released = advisory(function, key, adapter:)
      count_released(1, adapter:)
      report_lost(function, key) unless released
    rescue ActiveRecord::StatementInvalid, ActiveRecord::ConnectionNotEstablished => e
      return unless retry_or_give_up(e, keys.drop(index), shared:, again:, adapter:)

      break
    end
    settle(adapter:)
  end

  # A thread with no connection left fails again at each look at one, so
  # that unlock failure is reported once and nothing more is tried.
  def self.retry_or_give_up(error, remaining, shared:, again:, adapter:)
    adapter ||= connection
    transaction = (outermost_joinable_transaction(adapter) || adapter.current_transaction) if again && adapter.transaction_open?
    if transaction
      transaction.after_commit { release_session_locks(remaining, shared:, again: false, adapter:) }
      transaction.after_rollback { release_session_locks(remaining, shared:, again: false, adapter:) }
    else
      give_up(error, remaining.size, adapter:)
    end
    true
  rescue ActiveRecord::ConnectionNotEstablished
    Rails.error.report(error, handled: true, context: { projection_lock: "goes with its connection" })
    false
  end
  private_class_method :retry_or_give_up

  # The only reader and writer of a connection's lock count.
  def self.session_locks(adapter = connection)
    adapter.instance_variable_get(:@projection_session_locks) ||
      adapter.instance_variable_set(:@projection_session_locks, SessionLocks.new(0, false, 0, Mutex.new, false))
  end
  private_class_method :session_locks

  def self.report_lost(function, key)
    lost = LockLost.new("#{function}(#{key}) found no lock to let go")
    Rails.error.report(lost, handled: true, context: { projection_lock: key })
  end
  private_class_method :report_lost

  # Never below none: a reconnect loses locks the count still holds.
  def self.count_released(count, adapter:)
    session_locks(adapter).change { it.held = [ it.held - count, 0 ].max }
  end
  private_class_method :count_released

  # Locks a connection still holds after their unlock failed go with it. Its
  # outermost transaction ending settles it, as nothing else may be let go
  # on it later.
  def self.give_up(error, count, adapter:)
    Rails.error.report(error, handled: true, context: { projection_lock: "goes with its connection" })
    count_released(count, adapter:)
    session_locks(adapter).change { it.doomed = true }
    outermost = adapter.transaction_manager.instance_variable_get(:@stack).first
    outermost&.after_commit { settle(adapter:) }
    outermost&.after_rollback { settle(adapter:) }
  end
  private_class_method :give_up

  # A connection goes back to the pool holding no session lock. The retry
  # and the disposal above wait on a transaction's commit callbacks, and a
  # callback that raises before theirs skips both, so a connection that
  # still counts a lock, or is marked, is closed here, and its locks with it.
  # It reconnects at its next query. One checked in while a hold or a
  # transaction still runs on it keeps its locks, and is reported.
  #
  # @param adapter [ActiveRecord::ConnectionAdapters::AbstractAdapter]
  # @return [void]
  def self.let_go_at_checkin(adapter)
    locks = session_locks(adapter)
    locked, running = locks.change { [ it.doomed || it.held.positive?, it.running.positive? ] }
    # Only a checkin that skips the pool's release gets here mid-hold.
    return report_checked_in_mid_hold(adapter, "a hold") if running
    return unless locked
    # Closing it would roll back work its caller will go on to commit.
    return report_checked_in_mid_hold(adapter, "a transaction") if adapter.transaction_open?

    adapter.disconnect!
    locks.change do
      it.held = 0
      it.doomed = false
    end
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { projection_lock: "goes with its connection" })
  end

  def self.report_checked_in_mid_hold(adapter, what)
    error = CheckedInMidHold.new("a connection went back to the pool while #{what} was running on it")
    Rails.error.report(error, handled: true, context: { projection_lock: "checked in mid-hold", connection: adapter.object_id })
  end
  private_class_method :report_checked_in_mid_hold

  def self.settle(adapter:)
    adapter ||= connection
    return unless session_locks(adapter).change { it.doomed && it.held.zero? } && !adapter.transaction_open?

    adapter.throw_away!
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { projection_lock: "goes with its connection" })
  end
  private_class_method :settle

  # Uncached: the query cache would answer a repeated lock or unlock without
  # running it.
  def self.advisory(function, key, adapter: connection)
    adapter.uncached { adapter.select_value("SELECT #{function}(#{Integer(key)})") }
  end
  private_class_method :advisory

  # @param name [String]
  # @return [Integer] a stable 32-bit key for the advisory lock
  def self.lock_key(name)
    Zlib.crc32("projection_versions:#{name}")
  end

  # Moves a projection's stamp forward to `version` — never backwards — in one
  # statement, so two concurrent promotions cannot leave the lower one in
  # place. Used by the runbook's Path B to declare an out-of-band rebuild as
  # the version the coming CODE_VERSION bump will carry.
  #
  # @param name [String] a `PROJECTION_NAME`
  # @param version [Integer] non-negative target version
  # @return [ProjectionVersion] the row as it stands after the call
  # @raise [ArgumentError] for a negative version
  def self.promote!(name, version)
    raise ArgumentError, "version must be a non-negative integer, got #{version.inspect}" unless
      version.is_a?(Integer) && version >= 0

    with_operation_lock(name) do
      upsert(
        { name: name, version: version, applied_at: Time.current },
        unique_by: :name,
        on_duplicate: Arel.sql(<<~SQL.squish)
          version = GREATEST(projection_versions.version, EXCLUDED.version),
          applied_at = CASE WHEN EXCLUDED.version > projection_versions.version
                            THEN EXCLUDED.applied_at ELSE projection_versions.applied_at END
        SQL
      )
      find(name)
    end
  end
end
