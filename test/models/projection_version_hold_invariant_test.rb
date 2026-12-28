# frozen_string_literal: true

require "test_helper"

# Walks the rules on ProjectionVersion.holding over shapes of two nested
# holds, asking Postgres which advisory locks each backend holds.
class ProjectionVersionHoldInvariantTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  OUTER = ProjectionVersion.lock_key("invariant/outer")
  INNER = ProjectionVersion.lock_key("invariant/inner")

  Shape = Data.define(:outer, :inner, :kind, :release, :transaction) do
    def to_s = "outer #{outer}, inner #{inner}, #{kind} holds, release #{release}, transaction #{transaction}"
    def waits_for_commit? = kind == :waits && transaction == :joinable
  end

  Bypass = Data.define(:outer, :inner, :checkin, :lost_to) do
    def to_s = "outer #{outer}, inner #{inner}, checkin #{checkin}, lost to #{lost_to}"
  end

  SHAPES = %i[taken busy].product(%i[taken busy], %i[plain waits], %i[none inside_inner after_inner], %i[none joinable non_joinable])
    .map { |outer, inner, kind, release, transaction| Shape.new(outer:, inner:, kind:, release:, transaction:) }

  BYPASSES = %i[taken busy].product(%i[taken busy], %i[inside_inner after_inner], %i[idle another_thread maintenance])
    .map { |outer, inner, checkin, lost_to| Bypass.new(outer:, inner:, checkin:, lost_to:) }

  setup do
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    @other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                          host: config[:host], port: config[:port] }.compact)
    @pool = ActiveRecord::Base.connection_pool
    @other.exec("CREATE TABLE IF NOT EXISTS hold_invariant_writes (shape text)")
  end

  teardown do
    @pool.disconnect!
    wait_for { locks_by_pid.empty? }
    @other&.exec("DROP TABLE IF EXISTS hold_invariant_writes")
    @other&.close
  end

  SHAPES.each do |shape|
    should "keep every rule through the pool's release with #{shape}" do
      walk(shape)
    end
  end

  BYPASSES.each do |bypass|
    should "run no SQL from the holds and let their locks go at the next checkin with #{bypass}" do
      walk_bypass(bypass)
    end
  end

  private

  def walk(shape)
    taken = make_busy(shape.outer, shape.inner)
    connection = ActiveRecord::Base.connection
    released = false
    check = ->(name, running) { step("#{shape}, #{name}", connection, running.intersection(taken)) }

    around_transaction(connection, shape.transaction) do
      connection.execute("INSERT INTO hold_invariant_writes VALUES ('#{shape}')")
      hold(OUTER, shape.kind) do
        check.call("outer started", [ OUTER ])
        hold(INNER, shape.kind) do
          check.call("inner started", [ OUTER, INNER ])
          released = release_connection if shape.release == :inside_inner
          check.call("inside inner", [ OUTER, INNER ])
        end
        check.call("inner ended", [ OUTER ])
        assert_equal shape.waits_for_commit? && taken.include?(INNER), held_by_app?(INNER), "#{shape}: rule 3, the inner lock at its hold's end"
        released = release_connection if shape.release == :after_inner
        check.call("inside outer", [ OUTER ])
      end
      kept = shape.waits_for_commit? ? taken : []
      assert_equal kept.sort, [ OUTER, INNER ].select { held_by_app?(it) }.sort, "#{shape}: rule 3, the locks at the holds' end"
      assert_equal shape.transaction != :none || !released, connection.in_use?.present?, "#{shape}: rule 2, the release the holds held back"
      check_idle("#{shape}, holds ended")
    end

    assert_not held_by_app?(OUTER), "#{shape}: the outer lock outlived its transaction"
    assert_not held_by_app?(INNER), "#{shape}: the inner lock outlived its transaction"
    check_idle("#{shape}, transaction ended")
    assert_equal "1", written(shape), "#{shape}: the caller's write was lost"
  ensure
    free_busy
  end

  def walk_bypass(bypass)
    taken = make_busy(bypass.outer, bypass.inner)
    connection = ActiveRecord::Base.connection
    lost = nil

    reports = capture_error_reports(ProjectionVersion::CheckedInMidHold) do
      hold(OUTER, :plain) do
        hold(INNER, :plain) do
          lost = lose(connection, bypass.lost_to) if bypass.checkin == :inside_inner
        end
        lost = lose(connection, bypass.lost_to) if bypass.checkin == :after_inner
        assert held_by_app?(OUTER), "#{bypass}: the outer hold lost its lock while its block ran" if taken.include?(OUTER)
      end
    end

    assert_not_empty reports, "#{bypass}: the checkin mid-hold went unreported"
    assert_equal lost[:held].sort, locks_by_pid.fetch(lost[:pid], []).sort, "#{bypass}: a hold ran SQL on the connection it lost"
    next_checkin(connection, lost)
    wait_for { !backend_alive?(lost[:pid]) } if lost[:held].any?
    assert_empty locks_by_pid.fetch(lost[:pid], []), "#{bypass}: its locks outlived its next checkin"
    assert_not held_by_app?(OUTER)
    assert_not held_by_app?(INNER)
  ensure
    lost&.fetch(:go, nil)&.push(true)
    lost&.fetch(:thread, nil)&.join
    free_busy
  end

  def make_busy(outer, inner)
    @busy = { OUTER => outer, INNER => inner }.select { |_, state| state == :busy }.keys
    @busy.each { @other.exec("SELECT pg_advisory_lock(#{it})") }
    [ OUTER, INNER ] - @busy
  end

  def free_busy
    @busy&.each { @other.exec("SELECT pg_advisory_unlock(#{it})") }
  end

  def hold(key, kind, &)
    ProjectionVersion.holding(until_transaction_ends: kind == :waits) do |held, adapter|
      held << key if ProjectionVersion.take_session_locks(key, wait: false, adapter:).first
      yield
    end
  end

  def around_transaction(connection, transaction, &)
    case transaction
    when :none then yield
    when :joinable then connection.transaction(&)
    when :non_joinable then connection.transaction(joinable: false, &)
    end
  end

  def release_connection
    @pool.release_connection
    true
  end

  # Hands the connection to the pool without a release. Another thread, or
  # the pool's own maintenance, can then take it until told to go.
  def lose(connection, lost_to)
    pid = backend_pid(connection)
    held = locks_by_pid.fetch(pid, [])
    @pool.checkin(connection)
    return { pid:, held: } if lost_to == :idle

    taken = Queue.new
    go = Queue.new
    thread = Thread.new do
      if lost_to == :maintenance
        taken << @pool.send(:checkout_for_maintenance, connection)
        go.pop
        @pool.send(:return_from_maintenance, connection)
      else
        @pool.with_connection do |other|
          taken << other
          go.pop
        end
      end
    end
    assert_same connection, taken.pop, "the other thread got another connection"
    { pid:, held:, thread:, go: }
  end

  def next_checkin(connection, lost)
    if lost[:thread]
      lost.delete(:go) << true
      lost.delete(:thread).join
    else
      @pool.checkin(@pool.checkout.tap { assert_same connection, it })
    end
  end

  # Rules 1 and 4, read from the pool and from Postgres.
  def step(name, connection, running)
    assert connection.in_use?, "#{name}: rule 1, the connection went back to the pool"
    assert_equal ActiveSupport::IsolatedExecutionState.context, connection.owner, "#{name}: rule 1, another thread leases it"
    running.each { assert held_by_app?(it), "#{name}: rule 4, a running hold lost its lock" }
    check_idle(name)
  end

  def check_idle(name)
    idle = @pool.connections.reject(&:in_use?).filter_map { backend_pid(it) }
    carrying = locks_by_pid.slice(*idle)
    assert_empty carrying, "#{name}: rule 4, an idle connection carries #{carrying}"
  end

  def backend_pid(connection) = connection.instance_variable_get(:@raw_connection)&.backend_pid

  def locks_by_pid
    rows = @other.exec(<<~SQL).values
      SELECT pid, (classid::bigint << 32) | objid::bigint FROM pg_locks
      WHERE locktype = 'advisory' AND granted AND pid <> pg_backend_pid()
        AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
    SQL
    rows.group_by(&:first).transform_keys(&:to_i).transform_values { it.map { |_, key| key.to_i } }
  end

  # A closed connection's backend lets its locks go as it exits, a moment later.
  def backend_alive?(pid) = @other.exec_params("SELECT 1 FROM pg_stat_activity WHERE pid = $1", [ pid ]).ntuples.positive?

  def wait_for
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
    sleep 0.01 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
  end

  def held_by_app?(key) = locks_by_pid.values.flatten.include?(key)

  def written(shape)
    @other.exec_params("SELECT count(*) FROM hold_invariant_writes WHERE shape = $1", [ shape.to_s ]).getvalue(0, 0)
  end
end
