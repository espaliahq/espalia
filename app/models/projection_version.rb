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
  # has been reset or stamped by then.
  class LockUnavailable < StandardError; end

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
    key = lock_key(name)
    acquire_exclusive!(key, name:, tenant:)
    acquired = true
    yield
  ensure
    advisory("pg_advisory_unlock", key) if acquired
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

  def self.acquire_exclusive!(key, name:, tenant:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + rebuild_wait.to_f
    pause = 0.05
    until advisory("pg_try_advisory_lock", key)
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
    keys = [ tenant_streams_lock_key(stream[TENANT_PREFIX]), stream_lock_key(stream) ]
    session = !in_real_transaction?
    function = session ? "pg_try_advisory_lock_shared" : "pg_try_advisory_xact_lock_shared"
    taken = uncached { connection.select_rows(sanitize_sql_array([ "SELECT #{function}(?), #{function}(?)", *keys ])).first }
    held = keys.zip(taken).filter_map { |key, ok| key if ok && session }
    raise Rebuilding, "#{what} is being rebuilt; try again in a minute." unless taken.all?

    yield
  ensure
    release_when_transaction_ends(held) if held&.any?
  end

  # Takes every stream's rebuild lock of a tenant exclusively until the
  # current transaction ends, trying for {.rebuild_wait}, so writes to them
  # refuse while a global replay rebuilds the tenant.
  #
  # @param tenant [Tenant]
  # @raise [LockUnavailable] when writes hold it throughout
  def self.lock_tenant_streams_for_rebuild!(tenant)
    key = tenant_streams_lock_key(EventStreamNaming.org_structure_stream(tenant:)[TENANT_PREFIX])
    try_until(rebuild_wait, REBUILD_BACKOFF_CAP) { advisory("pg_try_advisory_xact_lock", key) } or
      raise LockUnavailable, "Could not lock tenant #{tenant.id}'s streams within #{rebuild_wait.inspect}: " \
                             "writes to them kept running. Nothing was reset or stamped. Run it again."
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

    held = []
    names.each do |name|
      key = lock_key(name)
      raise Rebuilding, message unless advisory("pg_try_advisory_lock_shared", key)

      held << key
    end
    yield
  ensure
    release_when_transaction_ends(held) if held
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
  def self.in_real_transaction?
    transactions = connection.transaction_manager.instance_variable_get(:@stack)
    transactions.any? && transactions.all?(&:joinable?)
  end
  private_class_method :in_real_transaction?

  # Under a test's own transaction, or none, the locks go when the outermost
  # transaction a write can join ends, or at once.
  def self.release_when_transaction_ends(keys)
    transaction = connection.current_transaction
    return release_shared(keys) unless transaction.joinable?

    transaction.after_commit { release_shared(keys) }
    transaction.after_rollback { release_shared(keys) }
  end
  private_class_method :release_when_transaction_ends

  # Each lock is let go, or its connection is thrown away, which lets go of
  # every lock it held. A failed statement aborts the transaction around it,
  # and an aborted transaction runs nothing more, an unlock included, until it
  # ends. A caller that rescues the failure ends it with COMMIT, which Postgres
  # runs as a rollback, so the unlock runs once more on either. The retry is
  # kept on the connection's transaction: Rails' public one runs a callback at
  # once when no write can join it. An unlock that fails with no transaction
  # open is reported once and its connection thrown away. Nothing here raises,
  # so a caller's own failure is the one it sees.
  def self.release_shared(keys, again: true)
    keys.each_with_index do |key, index|
      advisory("pg_advisory_unlock_shared", key)
    rescue ActiveRecord::StatementInvalid => e
      remaining = keys.drop(index)
      if !connection.transaction_open?
        discard_connection(e)
      elsif again
        connection.current_transaction.after_commit { release_shared(remaining, again: false) }
        connection.current_transaction.after_rollback { release_shared(remaining, again: false) }
      else
        Rails.error.report(e, handled: true, context: { projection_lock: "held until its connection closes" })
      end
      break
    end
  end
  private_class_method :release_shared

  def self.discard_connection(error)
    Rails.error.report(error, handled: true, context: { projection_lock: "connection thrown away" })
    connection.throw_away!
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { projection_lock: "connection thrown away" })
  end
  private_class_method :discard_connection

  # Uncached: the query cache would answer a repeated lock or unlock without
  # running it.
  def self.advisory(function, key)
    uncached { connection.select_value(sanitize_sql_array([ "SELECT #{function}(?)", key ])) }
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
