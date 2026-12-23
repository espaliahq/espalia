# frozen_string_literal: true

require "test_helper"

# Walks the rules on ProjectionVersion.holding across every shape of two
# nested holds, reading what Postgres says each backend holds.
class ProjectionVersionHoldInvariantTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  OUTER = ProjectionVersion.lock_key("invariant/outer")
  INNER = ProjectionVersion.lock_key("invariant/inner")

  Shape = Data.define(:outer, :inner, :checkin, :lost_to, :transaction) do
    def to_s = "outer #{outer}, inner #{inner}, checkin #{checkin}, lost to #{lost_to}, #{transaction ? 'in' : 'out of'} a transaction"
  end

  SHAPES = %i[taken busy].product(%i[taken busy], %i[none inside_inner after_inner], %i[idle another_thread maintenance], [ false, true ])
    .filter_map do |outer, inner, checkin, lost_to, transaction|
      next if checkin == :none && lost_to != :idle
      next if transaction && lost_to != :idle

      Shape.new(outer:, inner:, checkin:, lost_to:, transaction:)
    end

  setup do
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    @other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                          host: config[:host], port: config[:port] }.compact)
    @pool = ActiveRecord::Base.connection_pool
    @other.exec("CREATE TABLE IF NOT EXISTS hold_invariant_writes (shape text)")
  end

  teardown do
    @other&.exec("DROP TABLE IF EXISTS hold_invariant_writes")
    @other&.close
    @pool.disconnect!
  end

  SHAPES.each do |shape|
    should "keep every rule with #{shape}" do
      walk(shape)
    end
  end

  private

  def walk(shape)
    busy = [ (OUTER if shape.outer == :busy), (INNER if shape.inner == :busy) ].compact
    busy.each { @other.exec("SELECT pg_advisory_lock(#{it})") }
    thief = nil
    connection = ActiveRecord::Base.connection
    mid_hold = false

    capture_error_reports(ProjectionVersion::CheckedInMidHold) do
      around_transaction(connection, shape.transaction) do
        connection.execute("INSERT INTO hold_invariant_writes VALUES ('#{shape}')")
        hold(OUTER) do
          step("outer started", outer_running: shape.outer == :taken, mid_hold:)
          hold(INNER) do
            step("inner started", outer_running: shape.outer == :taken, mid_hold:)
            if shape.checkin == :inside_inner
              thief = lose(connection, shape.lost_to)
              mid_hold = true
            end
            step("inside inner", outer_running: shape.outer == :taken, mid_hold:)
          end
          step("inner ended", outer_running: shape.outer == :taken, mid_hold:)
          if shape.checkin == :after_inner
            thief = lose(connection, shape.lost_to)
            mid_hold = true
          end
          step("inside outer", outer_running: shape.outer == :taken, mid_hold:)
        end
      end
    end
    step("holds ended", outer_running: false, mid_hold: false) unless thief

    if thief
      thief[:go] << true
      thief[:thread].join
      step("#{shape.lost_to} handed it back", outer_running: false, mid_hold: false)
    end

    busy.each { @other.exec("SELECT pg_advisory_unlock(#{it})") }
    written = @other.exec_params("SELECT count(*) FROM hold_invariant_writes WHERE shape = $1", [ shape.to_s ]).getvalue(0, 0)
    assert_equal "1", written, "#{shape}: the caller's write was lost"
    assert free?(OUTER), "#{shape}: the outer lock outlived its hold"
    assert free?(INNER), "#{shape}: the inner lock outlived its hold"
  end

  def hold(key, &)
    ProjectionVersion.holding do |held, adapter|
      held << key if ProjectionVersion.take_session_locks(key, wait: false, adapter:).first
      yield
    end
  end

  def around_transaction(connection, open, &)
    open ? connection.transaction(&) : yield
  end

  # Hands the connection to the pool without a release, as a direct checkin
  # does. Another thread, or the pool's own maintenance, can then take it
  # until told to go.
  def lose(connection, lost_to)
    @pool.checkin(connection)
    return if lost_to == :idle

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
    { thread:, go: }
  end

  # Rule 4, read from Postgres: an idle connection carries no session lock,
  # except one checked in mid-hold, and a running outer hold keeps its lock.
  def step(name, outer_running:, mid_hold:)
    assert held_by_app?(OUTER), "#{name}: the outer hold lost its lock while its block ran" if outer_running
    return if mid_hold

    idle = @pool.connections.reject(&:in_use?).filter_map { it.instance_variable_get(:@raw_connection)&.backend_pid }
    carrying = locks_by_pid.slice(*idle)
    assert_empty carrying, "#{name}: an idle connection carries #{carrying}"
  end

  def locks_by_pid
    rows = @other.exec(<<~SQL).values
      SELECT pid, (classid::bigint << 32) | objid::bigint FROM pg_locks
      WHERE locktype = 'advisory' AND granted AND pid <> pg_backend_pid()
    SQL
    rows.group_by(&:first).transform_keys(&:to_i).transform_values { it.map { |_, key| key.to_i } }
  end

  def held_by_app?(key) = locks_by_pid.values.flatten.include?(key)

  def free?(key)
    return false unless @other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0) == "t"

    @other.exec("SELECT pg_advisory_unlock(#{key})")
    true
  end
end
