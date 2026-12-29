# frozen_string_literal: true

require "test_helper"

class ProjectionVersionTest < ActiveSupport::TestCase
  context "validations" do
    should validate_presence_of(:name)
    should validate_presence_of(:version)
    should validate_numericality_of(:version).only_integer.is_greater_than_or_equal_to(0)
  end

  should "key each stream's rebuild lock in 64 bits, where 32 would let unrelated streams share one" do
    keys = Array.new(64) { ProjectionVersion.stream_lock_key("tenant-t/PersonDev-#{SecureRandom.uuid}") }

    assert keys.all? { it.between?(-2**63, 2**63 - 1) }
    assert keys.any? { it.abs >= 2**32 }, "every key fits in 32 bits"
  end

  should "take every session-level advisory lock through the helpers that count it" do
    helpers = Rails.root.join("app/models/projection_version.rb")
    takers = Rails.root.glob("{app,lib}/**/*.{rb,rake}").select do |path|
      path != helpers && path.read.match?(/pg_(try_)?advisory_(un)?lock(_shared)?\b/)
    end

    assert_empty takers.map { |path| path.relative_path_from(Rails.root).to_s },
                 "take session-level locks with ProjectionVersion.take_session_locks and let go with " \
                 ".release_session_locks, so a failed unlock never throws away a connection an outer lock still needs"
  end

  should "hold back no release of the test's pinned connection, as its checkin does nothing" do
    ProjectionVersion.with_operation_lock("some/projection") do
      assert_not ProjectionVersion.keep_for_hold?(ActiveRecord::Base.connection)
    end
  end

  should "let go of a hold's locks on another thread that shares the test's connection, as a system test's server does" do
    connection = ActiveRecord::Base.connection
    key = ProjectionVersion.lock_key("some/projection")
    advisory = -> { connection.uncached { connection.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()") } }

    Thread.new do
      assert_same connection, ActiveRecord::Base.connection
      ProjectionVersion.with_operation_lock("some/projection") { }
    end.join

    assert_equal 0, advisory.call, "the hold left lock #{key} on the shared connection"
    assert_not ProjectionVersion.send(:session_locks, connection).doomed
  end

  context ".stamp!" do
    setup do
      stub_const("FakeProjection", Module.new do
        def self.const_missing(name)
          raise NameError, name.to_s
        end
      end)
      FakeProjection.const_set(:PROJECTION_NAME, "fake/projection")
      FakeProjection.const_set(:CODE_VERSION, 3)
    end

    teardown do
      # stub_const writes to Object — clean up so the constant doesn't leak
      # into other tests and create order-dependent pollution.
      Object.send(:remove_const, :FakeProjection) if Object.const_defined?(:FakeProjection)
    end

    should "create a new row when none exists" do
      ProjectionVersion.where(name: "fake/projection").delete_all

      assert_difference "ProjectionVersion.count", 1 do
        ProjectionVersion.stamp!(FakeProjection)
      end

      row = ProjectionVersion.find("fake/projection")
      assert_equal 3, row.version
      assert_not_nil row.applied_at
    end

    should "upsert when row exists" do
      ProjectionVersion.create!(name: "fake/projection", version: 1, applied_at: 1.day.ago)

      assert_no_difference "ProjectionVersion.count" do
        ProjectionVersion.stamp!(FakeProjection)
      end

      assert_equal 3, ProjectionVersion.find("fake/projection").version
    end
  end

  private

  def stub_const(name, value)
    Object.send(:remove_const, name) if Object.const_defined?(name)
    Object.const_set(name, value)
  end

  context ".promote!" do
    should "create a missing stamp and move an existing one forward only" do
      row = ProjectionVersion.promote!("some/projection", 3)
      assert_equal 3, row.version

      assert_equal 5, ProjectionVersion.promote!("some/projection", 5).version
      assert_equal 5, ProjectionVersion.promote!("some/projection", 4).version, "a lower write cannot regress the stamp"
    end

    should "keep applied_at from the write that actually moved the stamp" do
      ProjectionVersion.promote!("some/projection", 5)
      moved_at = ProjectionVersion.find("some/projection").applied_at

      travel 1.hour do
        assert_equal moved_at.to_i, ProjectionVersion.promote!("some/projection", 4).applied_at.to_i
      end
    end

    should "hold the projection's advisory lock while a stamp operation runs" do
      key = ProjectionVersion.lock_key("some/projection")
      # Transactional tests share one connection across threads, so a real
      # second session needs its own PG connection.
      cfg = ActiveRecord::Base.connection_db_config.configuration_hash
      other = PG.connect({ dbname: cfg[:database], user: cfg[:username], password: cfg[:password],
                           host: cfg[:host], port: cfg[:port] }.compact)
      try_lock = lambda do
        got = other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0) == "t"
        other.exec("SELECT pg_advisory_unlock(#{key})") if got
        got
      end

      ProjectionVersion.with_operation_lock("some/projection") do
        assert_equal false, try_lock.call, "another session must wait while the operation runs"
      end
      assert_equal true, try_lock.call, "the lock is released afterwards"
    ensure
      other&.close
    end

    should "keep trying for a lock another session holds, and take it once let go" do
      key = ProjectionVersion.lock_key("some/projection")
      cfg = ActiveRecord::Base.connection_db_config.configuration_hash
      other = PG.connect({ dbname: cfg[:database], user: cfg[:username], password: cfg[:password],
                           host: cfg[:host], port: cfg[:port] }.compact)
      other.exec("SELECT pg_advisory_lock(#{key})")
      releaser = Thread.new { sleep 0.3; other.exec("SELECT pg_advisory_unlock(#{key})") }

      assert_equal :ran, ProjectionVersion.with_operation_lock("some/projection") { :ran }
    ensure
      releaser&.join
      other&.close
    end

    should "give up loudly once the wait runs out, naming the projection and tenant, and run nothing" do
      key = ProjectionVersion.lock_key("some/projection")
      cfg = ActiveRecord::Base.connection_db_config.configuration_hash
      other = PG.connect({ dbname: cfg[:database], user: cfg[:username], password: cfg[:password],
                           host: cfg[:host], port: cfg[:port] }.compact)
      other.exec("SELECT pg_advisory_lock(#{key})")
      tenant = create(:tenant)
      ran = false

      error = ProjectionVersion.stub(:rebuild_wait, 0.2.seconds) do
        assert_raises(ProjectionVersion::LockUnavailable) do
          ProjectionVersion.with_operation_lock("some/projection", tenant:) { ran = true }
        end
      end

      assert_not ran
      assert_match "some/projection", error.message
      assert_match "tenant #{tenant.id}", error.message
      other.exec("SELECT pg_advisory_unlock(#{key})")
      assert_equal "t", other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0), "it holds nothing after giving up"
    ensure
      other&.close
    end

    should "never queue, so a write that checks meanwhile is not refused by a waiting rebuild" do
      key = ProjectionVersion.lock_key("some/projection")
      cfg = ActiveRecord::Base.connection_db_config.configuration_hash
      holder, writer = 2.times.map do
        PG.connect({ dbname: cfg[:database], user: cfg[:username], password: cfg[:password],
                     host: cfg[:host], port: cfg[:port] }.compact)
      end
      holder.exec("SELECT pg_advisory_lock_shared(#{key})")
      tried = Queue.new
      take = ProjectionVersion.method(:take_session_locks)
      spy = ->(*keys, **options) { take.call(*keys, **options).tap { tried << true } }
      waiting = nil
      ProjectionVersion.stub(:take_session_locks, spy) do
        waiting = Thread.new do
          ProjectionVersion.connection_pool.with_connection do
            ProjectionVersion.stub(:rebuild_wait, 1.second) do
              ProjectionVersion.with_operation_lock("some/projection") { }
            rescue ProjectionVersion::LockUnavailable
              nil
            end
          end
        end
        tried.pop(timeout: 5) or flunk("the rebuild never finished an attempt at its lock")
      end

      assert_equal "t", writer.exec("SELECT pg_try_advisory_lock_shared(#{key})").getvalue(0, 0)
    ensure
      holder&.close
      waiting&.join
      writer&.close
    end

    context ".unless_rebuilding" do
      setup do
        config = ActiveRecord::Base.connection_db_config.configuration_hash
        @other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                              host: config[:host], port: config[:port] }.compact)
        @key = ProjectionVersion.lock_key("some/projection")
      end

      teardown { @other&.close }

      should "run the write while no rebuild holds the projection, and keep one from starting meanwhile" do
        held = ProjectionVersion.unless_rebuilding("some/projection") do
          @other.exec("SELECT pg_try_advisory_lock(#{@key})").getvalue(0, 0)
        end

        assert_equal "f", held
        assert_equal "t", @other.exec("SELECT pg_try_advisory_lock(#{@key})").getvalue(0, 0), "the write lets go afterwards"
      end

      should "refuse at once while a rebuild holds any of the projections, saying to try again" do
        @other.exec("SELECT pg_advisory_lock(#{@key})")
        ran = false

        error = assert_raises(ProjectionVersion::Rebuilding) do
          ProjectionVersion.unless_rebuilding("other/projection", "some/projection") { ran = true }
        end

        assert_not ran
        assert_equal "The Org Graph is being rebuilt; try again in a minute.", error.message
        @other.exec("SELECT pg_advisory_unlock(#{@key})")
        other_key = ProjectionVersion.lock_key("other/projection")
        assert_equal "t", @other.exec("SELECT pg_try_advisory_lock(#{other_key})").getvalue(0, 0),
                     "the lock it did take is let go"
      end

      should "let go each time under the query cache, which would answer a repeated unlock unrun" do
        ActiveRecord::Base.cache do
          2.times { ProjectionVersion.unless_rebuilding("some/projection") { } }
        end

        assert_equal "t", @other.exec("SELECT pg_try_advisory_lock(#{@key})").getvalue(0, 0)
      end

      should "let go once the transaction a failed statement aborted rolls back" do
        assert_raises(ActiveRecord::StatementInvalid) do
          ActiveRecord::Base.transaction(requires_new: true) do
            ProjectionVersion.unless_rebuilding("some/projection") { ActiveRecord::Base.connection.execute("SELECT 1/0") }
          end
        end

        assert_equal "t", @other.exec("SELECT pg_try_advisory_lock(#{@key})").getvalue(0, 0)
      end
    end

    should "hold every projection's lock through .with_operation_locks" do
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                           host: config[:host], port: config[:port] }.compact)
      free = ->(name) { other.exec("SELECT pg_try_advisory_lock_shared(#{ProjectionVersion.lock_key(name)})").getvalue(0, 0) == "t" }

      ProjectionVersion.with_operation_locks(%w[b/projection a/projection]) do
        assert_not free.call("a/projection")
        assert_not free.call("b/projection")
      end
    ensure
      other&.close
    end

    should "reject a negative or non-integer version" do
      assert_raises(ArgumentError) { ProjectionVersion.promote!("some/projection", -1) }
      assert_raises(ArgumentError) { ProjectionVersion.promote!("some/projection", "5") }
    end
  end
end

# A real COMMIT needs a transaction of its own, outside the one each
# transactional test runs in. These tests take locks and write no rows.
class ProjectionVersionCommitTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  should "let go of the rebuild guard once a caller that rescued the failure commits the aborted transaction" do
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                         host: config[:host], port: config[:port] }.compact)
    key = ProjectionVersion.lock_key("some/projection")

    ActiveRecord::Base.transaction do
      ProjectionVersion.unless_rebuilding("some/projection") { ActiveRecord::Base.connection.execute("SELECT 1/0") }
    rescue ActiveRecord::StatementInvalid
      nil
    end

    assert_equal "t", other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0)
  ensure
    other&.close
  end

  should "let go of the keys it was granted when a later key fails, and raise that failure" do
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                         host: config[:host], port: config[:port] }.compact)
    first, second = ProjectionVersion.lock_key("some/projection"), ProjectionVersion.lock_key("other/projection")
    other.exec("SELECT pg_advisory_lock(#{second})")
    connection = ActiveRecord::Base.connection
    timeout = connection.select_value("SHOW statement_timeout")

    connection.execute("SET statement_timeout = '200ms'")
    assert_raises(ActiveRecord::QueryCanceled) { ProjectionVersion.take_session_locks(first, second) }
    connection.execute("SET statement_timeout = #{connection.quote(timeout)}")

    held = connection.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()")
    assert_equal 0, held, "a key granted before the failure stays held"
  ensure
    ActiveRecord::Base.connection.execute("SET statement_timeout = #{ActiveRecord::Base.connection.quote(timeout)}") if timeout
    ActiveRecord::Base.connection.execute("SELECT pg_advisory_unlock_all()")
    other&.close
  end

  # An MCP approval runs the write inside a transaction of its own, which
  # commits only after the write's block returns.
  should "hold the rebuild guard until the transaction around the write commits or rolls back" do
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                         host: config[:host], port: config[:port] }.compact)
    key = ProjectionVersion.lock_key("some/projection")
    free = -> { other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0) == "t" && other.exec("SELECT pg_advisory_unlock(#{key})") }

    ActiveRecord::Base.transaction do
      ProjectionVersion.unless_rebuilding("some/projection") { }
      assert_not free.call, "a rebuild could start before the write commits"
    end
    assert free.call, "the commit lets go"

    ActiveRecord::Base.transaction do
      ProjectionVersion.unless_rebuilding("some/projection") { }
      raise ActiveRecord::Rollback
    end
    assert free.call, "the rollback lets go"
  ensure
    other&.close
  end

  context "when an unlock fails" do
    setup do
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      @other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                            host: config[:host], port: config[:port] }.compact)
      @key = ProjectionVersion.lock_key("some/projection")
      @connection = ActiveRecord::Base.connection
    end

    teardown { @other&.close }

    should "throw the connection away with no transaction open, keeping the caller's own failure" do
      reports = capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY) do
          error = assert_raises(RuntimeError) { ProjectionVersion.unless_rebuilding("some/projection") { raise "the caller's failure" } }
          assert_equal "the caller's failure", error.message
        end
      end

      assert_equal 1, reports.size
      assert_not_same @connection, ActiveRecord::Base.connection
      assert free?, "the lock outlived its connection"
    end

    should "try once more as the transaction ends, then let go" do
      failing_unlocks(1) do
        ActiveRecord::Base.transaction(joinable: false) { ProjectionVersion.unless_rebuilding("some/projection") { } }
      end

      assert_same @connection, ActiveRecord::Base.connection
      assert free?
    end

    should "try once more as the transaction ends, then throw the connection away" do
      reports = capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY) do
          ActiveRecord::Base.transaction(joinable: false) { ProjectionVersion.unless_rebuilding("some/projection") { } }
        end
      end

      assert_equal 1, reports.size
      assert_not_same @connection, ActiveRecord::Base.connection
      assert free?, "the lock outlived its connection"
    end

    should "keep an outer guard while an inner unlock fails, then throw the connection away as it ends" do
      stream = "tenant-x/Person-y"
      inner = ProjectionVersion.stream_lock_key(stream)

      reports = capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY, key: inner) do
          ProjectionVersion.unless_rebuilding("some/projection") do
            ProjectionVersion.writing_stream(stream, what: "Someone's facts") { }

            assert held?(@key), "the outer guard went with the inner unlock"
            assert_same @connection, ActiveRecord::Base.connection
          end
        end
      end

      assert_equal 1, reports.size
      assert_not_same @connection, ActiveRecord::Base.connection
      assert free?(@key)
      assert free?(inner), "the inner lock outlived its connection"
    end

    should "keep a sync's cut-over hold and guard while its innermost unlock fails, then throw the connection away" do
      tenant = Struct.new(:id) { def reload = self }.new(SecureRandom.uuid)
      hold = OrgGraph::PeopleCutover.lock_key(tenant)
      stream = "tenant-#{tenant.id}/Person-y"
      inner = ProjectionVersion.stream_lock_key(stream)

      reports = capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY, key: inner) do
          OrgGraph::PeopleCutover.hold_off(tenant) do
            ProjectionVersion.unless_rebuilding("some/projection") do
              ProjectionVersion.writing_stream(stream, what: "Someone's facts") { }

              assert held?(@key), "the guard went with the inner unlock"
            end

            assert held?(hold), "the cut-over hold went with the inner unlock"
            assert_same @connection, ActiveRecord::Base.connection
          end
        end
      end

      assert_equal 1, reports.size
      assert_not_same @connection, ActiveRecord::Base.connection
      [ hold, @key, inner ].each { |key| assert free?(key), "lock #{key} outlived its connection" }
    end

    should "throw the connection away once the outermost transaction ends when the retry fails inside another" do
      reports = capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY) do
          ActiveRecord::Base.transaction(joinable: false) do
            ActiveRecord::Base.transaction(joinable: false) do
              ActiveRecord::Base.transaction { ProjectionVersion.unless_rebuilding("some/projection") { } }
            end

            assert_same @connection, ActiveRecord::Base.connection
          end
        end
      end

      assert_equal 1, reports.size
      assert_not_same @connection, ActiveRecord::Base.connection
      assert free?, "the lock outlived its connection"
    end

    should "query and lock on the same thread after the connection is thrown away" do
      capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY) do
          ActiveRecord::Base.transaction(joinable: false) { ProjectionVersion.unless_rebuilding("some/projection") { } }
        end
      end
      replacement = ActiveRecord::Base.connection

      assert_not_same @connection, replacement
      assert_equal 1, replacement.select_value("SELECT 1")
      assert_kind_of Integer, ProjectionVersion.count
      ProjectionVersion.unless_rebuilding("some/projection") { assert held?(@key) }
      assert_same replacement, ActiveRecord::Base.connection
      assert free?
    end

    should "report an unlock that finds its lock already gone, once" do
      reports = capture_error_reports(ProjectionVersion::LockLost) do
        ProjectionVersion.unless_rebuilding("some/projection") do
          @connection.select_value("SELECT pg_advisory_unlock_shared(#{@key})")
        end
      end

      assert_equal 1, reports.size
      assert_includes reports.first.error.message, @key.to_s
      assert_same @connection, ActiveRecord::Base.connection
    end

    should "keep the caller's own failure when the connection is gone by the unlock" do
      reports = capture_error_reports(ActiveRecord::ConnectionNotEstablished) do
        failing_unlocks(Float::INFINITY, error: ActiveRecord::ConnectionNotEstablished) do
          error = assert_raises(RuntimeError) { ProjectionVersion.unless_rebuilding("some/projection") { raise "the caller's failure" } }
          assert_equal "the caller's failure", error.message
        end
      end

      assert_equal 1, reports.size
      assert_not_same @connection, ActiveRecord::Base.connection
      assert free?, "the lock outlived its connection"
    end

    should "keep the caller's own failure when the thread has no connection left at unless_rebuilding's unlock" do
      assert_caller_failure_survives_lost_connection([ @key ]) do |&block|
        ProjectionVersion.unless_rebuilding("some/projection", &block)
      end
    end

    should "keep the caller's own failure when the thread has no connection left at with_operation_lock's unlock" do
      assert_caller_failure_survives_lost_connection([ @key ], shared: false) do |&block|
        ProjectionVersion.with_operation_lock("some/projection", &block)
      end
    end

    should "keep the caller's own failure when the thread has no connection left at writing_stream's unlock" do
      stream = "tenant-t/PersonDev-#{SecureRandom.uuid}"
      keys = [ ProjectionVersion.tenant_streams_lock_key("tenant-t"), ProjectionVersion.stream_lock_key(stream) ]

      assert_caller_failure_survives_lost_connection(keys) do |&block|
        ProjectionVersion.writing_stream(stream, what: "Someone's facts", &block)
      end
    end

    should "let go as the connection goes back to the pool when an earlier commit callback skips the retry" do
      [ 1, Float::INFINITY ].each do |failures|
        capture_error_reports(ActiveRecord::StatementInvalid) do
          failing_unlocks(failures) do
            assert_raises(RuntimeError) do
              ActiveRecord::Base.transaction(joinable: false) do
                ActiveRecord::Base.connection.current_transaction.after_commit { raise "an earlier callback fails" }
                ProjectionVersion.unless_rebuilding("some/projection") { }
              end
            end
          end
        end

        ActiveRecord::Base.connection_pool.release_connection

        assert free?, "the lock outlived its connection's checkin after #{failures} failed unlocks"
        assert_equal 1, ActiveRecord::Base.connection.select_value("SELECT 1")
        @connection = ActiveRecord::Base.connection
      end
    end

    should "leave the retry to the transaction around the savepoints, and let go at checkin when an earlier commit callback skips it" do
      reports = capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY) do
          assert_raises(RuntimeError) do
            ActiveRecord::Base.transaction(joinable: false) do
              ActiveRecord::Base.connection.current_transaction.after_commit { raise "an earlier callback fails" }
              ActiveRecord::Base.transaction(requires_new: true) do
                ActiveRecord::Base.transaction(requires_new: true) do
                  ProjectionVersion.unless_rebuilding("some/projection") { }
                  raise ActiveRecord::Rollback
                end
                raise ActiveRecord::Rollback
              end

              locks = ProjectionVersion.send(:session_locks, @connection)
              assert_equal [ false, 1 ], [ locks.doomed, locks.held ], "the retry ran as a savepoint rolled back, inside the transaction around it"
            end
          end
        end
      end

      assert_empty reports, "a failed unlock gave up before the transaction around the savepoints ended"
      assert held?(@key), "the retry ran despite the earlier callback"
      ActiveRecord::Base.connection_pool.release_connection

      assert free?, "the lock outlived its connection's checkin"
      assert_equal 1, ActiveRecord::Base.connection.select_value("SELECT 1")
    end

    should "keep a connection released inside a transaction around a hold with its thread until a release outside it" do
      stream = "tenant-t/PersonDev-#{SecureRandom.uuid}"
      pool = ActiveRecord::Base.connection_pool

      ActiveRecord::Base.transaction do
        ProjectionVersion.writing_stream(stream, what: "Someone's facts") { pool.release_connection }

        assert_same @connection, pool.active_connection, "the hold's end checked the connection in mid-transaction"
        assert_not_same @connection, Thread.new { pool.with_connection { it } }.value
        assert @connection.transaction_open?
      end

      assert @connection.active?
      assert free?(ProjectionVersion.stream_lock_key(stream))
      pool.release_connection
      assert_not pool.active_connection?
    end

    should "keep a connection that holds no lock open as it goes back to the pool" do
      ProjectionVersion.unless_rebuilding("some/projection") { }
      ActiveRecord::Base.connection_pool.release_connection

      assert @connection.active?
    end

    should "keep the lock count when the connection will not close, and close it at the next checkin" do
      capture_error_reports(ActiveRecord::StatementInvalid) do
        failing_unlocks(Float::INFINITY) do
          assert_raises(RuntimeError) do
            ActiveRecord::Base.transaction(joinable: false) do
              @connection.current_transaction.after_commit { raise "an earlier callback fails" }
              ProjectionVersion.unless_rebuilding("some/projection") { }
            end
          end
        end
      end

      reports = capture_error_reports(IOError) do
        @connection.stub(:disconnect!, -> { raise IOError, "the socket would not close" }) do
          ActiveRecord::Base.connection_pool.release_connection
        end
      end

      assert_equal 1, reports.size
      assert_equal "f", @other.exec("SELECT pg_try_advisory_lock(#{@key})").getvalue(0, 0), "the lock went before its connection closed"

      ActiveRecord::Base.connection_pool.with_connection { |connection| assert_same @connection, connection }

      assert free?, "the next checkin left the lock held"
    end

    should "let the connection's unlocks run once the failing block ends" do
      failing_unlocks(Float::INFINITY) { }

      ProjectionVersion.unless_rebuilding("some/projection") { }

      assert_same @connection, ActiveRecord::Base.connection
      assert free?
    end
  end

  should "let go of the rebuild guard even when an earlier commit callback raises" do
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                         host: config[:host], port: config[:port] }.compact)
    key = ProjectionVersion.lock_key("some/projection")

    [ false, true ].each do |in_savepoint|
      assert_raises(RuntimeError) do
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.current_transaction.after_commit { raise "an earlier callback fails" }
          ActiveRecord::Base.transaction(requires_new: in_savepoint) do
            ProjectionVersion.unless_rebuilding("some/projection") { }
          end
        end
      end

      assert_equal "t", other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0), "in a savepoint: #{in_savepoint}"
      other.exec("SELECT pg_advisory_unlock(#{key})")
    end
  ensure
    other&.close
  end

  context "when a savepoint around a hold rolls back" do
    setup do
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      @other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                            host: config[:host], port: config[:port] }.compact)
      @key = ProjectionVersion.lock_key("some/projection")
    end

    teardown { @other&.close }

    should "keep the rebuild guard until the transaction around the savepoint ends" do
      ActiveRecord::Base.transaction(joinable: false) do
        ActiveRecord::Base.transaction do
          ActiveRecord::Base.transaction(requires_new: true) do
            ProjectionVersion.unless_rebuilding("some/projection") { }
            raise ActiveRecord::Rollback
          end

          assert_equal "f", @other.exec("SELECT pg_try_advisory_lock(#{@key})").getvalue(0, 0),
                       "the guard went as the savepoint rolled back, while the transaction around it could still write"
        end
      end

      assert_equal "t", @other.exec("SELECT pg_try_advisory_lock(#{@key})").getvalue(0, 0)
      @other.exec("SELECT pg_advisory_unlock(#{@key})")
    end

    # Why the guard inside a real transaction needs no release of its own.
    should "free a transaction-level lock taken inside it" do
      connection = ActiveRecord::Base.connection
      held = -> { connection.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND objid = #{@key & 0xffffffff} AND pid = pg_backend_pid()") }

      ActiveRecord::Base.transaction do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("SELECT pg_advisory_xact_lock_shared(#{@key})")
          assert_equal 1, connection.uncached { held.call }
          raise ActiveRecord::Rollback
        end

        assert_equal 0, connection.uncached { held.call }
      end
    end
  end

  context "when a hold's connection goes back to the pool" do
    setup do
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      @other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                            host: config[:host], port: config[:port] }.compact)
      @key = ProjectionVersion.lock_key("some/projection")
    end

    teardown { @other&.close }

    should "make the held-back release even when an interrupt lands as the last hold ends" do
      pool = ActiveRecord::Base.connection_pool
      armed = Queue.new
      connection = nil
      interrupted = false
      pending_at_release = false
      thread = nil
      # The reaper leases idle connections to itself and checks in those of dead threads, so either
      # would hide or fake the release this asserts; keep it out until the assertion has run.
      pool.reaper_lock do
        thread = Thread.new do
          ProjectionVersion.holding do
            connection = ActiveRecord::Base.connection
            pool.release_connection
            locks = ProjectionVersion.send(:session_locks, connection)
            gate = locks.mutex
            paused = false
            locks.mutex = Object.new.tap do |slow|
              slow.define_singleton_method(:synchronize) do |&block|
                unless paused
                  paused = true
                  armed << true
                  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
                  Thread.pass until Thread.pending_interrupt? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
                  pending_at_release = Thread.pending_interrupt?
                end
                gate.synchronize(&block)
              end
            end
          end
        rescue Interrupt
          interrupted = true
        end
        armed.pop
        thread.raise(Interrupt)
        thread.join

        assert pending_at_release, "the release ran with no interrupt waiting, so nothing tested the release under one"
        assert interrupted, "the interrupt never reached the hold's thread"

        locks = ProjectionVersion.send(:session_locks, connection)
        assert_not connection.in_use?,
                   "the release the hold held back was lost: owner #{connection.owner.inspect} " \
                   "(the hold's thread #{thread.inspect}), release_waiting #{locks.release_waiting}, " \
                   "running #{locks.running}, transaction open #{connection.transaction_open?}"
      end
    ensure
      ProjectionVersion.send(:session_locks, connection).mutex = Mutex.new if connection
    end

    should "hold back no release for the next owner after a checkin mid-hold" do
      pool = ActiveRecord::Base.connection_pool
      connection = nil
      capture_error_reports(ProjectionVersion::CheckedInMidHold) do
        ProjectionVersion.holding do
          connection = ActiveRecord::Base.connection
          pool.release_connection
          pool.checkin(connection)
        end
      end

      ProjectionVersion.holding { assert_same connection, ActiveRecord::Base.connection }

      assert connection.in_use?, "a release asked for by the last owner took this thread's connection"
      assert_same connection, pool.active_connection
    end

    should "keep its lock and connection through nested with_connection blocks" do
      ProjectionVersion.with_operation_lock("some/projection") do
        connection = ActiveRecord::Base.connection
        ActiveRecord::Base.with_connection do |outer|
          ActiveRecord::Base.with_connection do |inner|
            assert_same connection, outer
            assert_same connection, inner
            inner.select_value("SELECT 1")
          end
          assert held?(@key)
        end
        assert held?(@key)
        assert_same connection, ActiveRecord::Base.connection
      end

      assert free?
    end

    should "keep its connection from another thread when an executor around part of it releases it" do
      assert_not Rails.application.executor.active?, "a rake task runs outside the executor"
      pool = ActiveRecord::Base.connection_pool

      reports = capture_error_reports(ProjectionVersion::CheckedInMidHold) do
        ProjectionVersion.with_operation_lock("some/projection") do
          connection = ActiveRecord::Base.connection
          Rails.application.executor.wrap { ActiveRecord::Base.connection.select_value("SELECT 1") }
          taken = Thread.new { pool.with_connection { it } }.value

          assert_not_same connection, taken, "another thread checked out the hold's connection"
          assert_same connection, ActiveRecord::Base.connection
          assert held?(@key), "the hold lost its lock"
        end
      end

      assert_empty reports
      assert_not pool.active_connection?, "the release the executor asked for never ran"
      assert free?
    end

    should "make a held-back release once the outermost hold ends, not before" do
      pool = ActiveRecord::Base.connection_pool
      connection = ActiveRecord::Base.connection

      ProjectionVersion.with_operation_lock("some/projection") do
        ProjectionVersion.unless_rebuilding("other/projection") { pool.release_connection }

        assert pool.active_connection?, "the inner hold made the release while the outer still ran"
        assert_not_same connection, Thread.new { pool.with_connection { it } }.value
      end

      assert_not pool.active_connection?
      assert_same connection, Thread.new { pool.with_connection { it } }.value, "the release left the connection out of the pool"
      assert free?
    end

    should "take every lock of a hold on the hold's own connection" do
      pool = ActiveRecord::Base.connection_pool
      first = ActiveRecord::Base.connection
      second = pool.checkout
      stream = "tenant-t/PersonDev-#{SecureRandom.uuid}"
      keys = [ ProjectionVersion.tenant_streams_lock_key("tenant-t"), ProjectionVersion.stream_lock_key(stream) ]
      calls = 0
      advisory = lambda do |adapter|
        adapter.uncached { adapter.select_value("SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid()") }
      end

      ProjectionVersion.stub(:connection, -> { (calls += 1) == 1 ? first : second }) do
        ProjectionVersion.writing_stream(stream, what: "Someone's facts") do
          assert_equal [ 2, 0 ], [ advisory.call(first), advisory.call(second) ]
        end
      end

      assert keys.all? { free?(it) }
    ensure
      pool.checkin(second) if second
    end

    should "keep its locks until the connection's next checkin when the hold ends after a checkin left it idle" do
      pool = ActiveRecord::Base.connection_pool
      connection = nil

      reports = capture_error_reports(ProjectionVersion::CheckedInMidHold) do
        ProjectionVersion.with_operation_lock("some/projection") do
          connection = ActiveRecord::Base.connection
          pool.checkin(connection)
        end
      end

      assert_equal 1, reports.size
      assert_not free?, "the hold ran SQL on a connection it no longer owned"
      next_checkin(pool, connection)

      assert free?
    end

    should "keep an outer hold's lock when an inner hold ends after a checkin, both going at the next checkin" do
      pool = ActiveRecord::Base.connection_pool
      connection = nil
      inner_key = ProjectionVersion.lock_key("other/projection")
      outer_kept = nil

      capture_error_reports(ProjectionVersion::CheckedInMidHold) do
        ProjectionVersion.with_operation_lock("some/projection") do
          ProjectionVersion.with_operation_lock("other/projection") do
            connection = ActiveRecord::Base.connection
            pool.checkin(connection)
          end
          outer_kept = !free?
        end
      end
      next_checkin(pool, connection)

      assert outer_kept, "the outer hold lost its lock while its block ran"
      assert free?
      assert free?(inner_key)
    end

    should "run nothing on its connection once another thread owns it, and close it at that thread's checkin" do
      pool = ActiveRecord::Base.connection_pool
      taken = Queue.new
      done = Queue.new
      thief = nil
      locks = nil

      reports = capture_error_reports(ProjectionVersion::CheckedInMidHold) do
        ProjectionVersion.with_operation_lock("some/projection") do
          connection = ActiveRecord::Base.connection
          locks = ProjectionVersion.send(:session_locks, connection)
          pool.checkin(connection)
          thief = Thread.new do
            pool.with_connection do |other|
              other.transaction do
                taken << other
                done.pop
                other.select_value("SELECT 1")
              end
            end
          end

          assert_same connection, taken.pop, "the other thread got another connection"
        end
      end

      assert_equal 1, reports.size
      assert_equal 1, locks.held, "the hold ran its release on the other thread's connection"
      assert held?(@key)

      done << true
      thief.join

      assert free?, "the other thread's checkin left the lock held"
    ensure
      done << true
      thief&.join
    end

    should "let go on the connection it started on when the thread's connection changes mid-hold" do
      pool = ActiveRecord::Base.connection_pool
      first = ActiveRecord::Base.connection
      second = pool.checkout
      locks = ->(adapter) { ProjectionVersion.send(:session_locks, adapter) }
      locks.call(second).held = 1
      switched = false

      reports = capture_error_reports(ProjectionVersion::LockLost) do
        ProjectionVersion.stub(:connection, -> { switched ? second : first }) do
          ProjectionVersion.with_operation_lock("some/projection") { switched = true }
        end
      end

      assert_empty reports, "the unlock ran on the thread's new connection"
      assert free?
      assert_equal [ 0, 0 ], [ locks.call(first).held, locks.call(first).running ]
      assert_equal 1, locks.call(second).held, "the release counted on the thread's new connection"
    ensure
      locks&.call(second)&.held = 0
      pool.checkin(second) if second
    end

    should "never lower the count when an interrupt lands before the hold counts itself" do
      locks = ProjectionVersion.send(:session_locks)
      interrupted = Class.new(StandardError)

      change = locks.method(:change)
      calls = 0
      interrupt_first = ->(&block) { (calls += 1) == 1 ? raise(interrupted) : change.call(&block) }

      locks.stub(:change, interrupt_first) do
        assert_raises(interrupted) { ProjectionVersion.with_operation_lock("some/projection") { flunk "the block ran" } }
      end
      assert_equal 0, locks.running

      ProjectionVersion.with_operation_lock("some/projection") do
        Rails.application.executor.wrap { ActiveRecord::Base.connection.select_value("SELECT 1") }

        assert held?(@key), "the next hold lost its lock as its connection went back to the pool"
      end
      assert free?
    end

    should "hold back an interrupt aimed inside the count until the count and its mark agree" do
      interrupted = Class.new(StandardError)
      inside = Queue.new
      go = Queue.new
      locks = nil
      counted_before_delivery = nil
      ran = false

      holder = Thread.new do
        locks = ProjectionVersion.send(:session_locks)
        change = locks.method(:change)
        calls = 0
        pause_first = lambda do |&block|
          next change.call(&block) unless (calls += 1) == 1

          inside << true
          go.pop
          change.call(&block).tap { counted_before_delivery = locks.running }
        end
        locks.stub(:change, pause_first) { ProjectionVersion.with_operation_lock("some/projection") { ran = true } }
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end
      inside.pop
      holder.raise(interrupted)
      go << true

      assert_raises(interrupted) { holder.join }
      assert_equal 1, counted_before_delivery, "the interrupt landed before the count rose"
      assert_not ran, "the interrupt was swallowed and the hold's block ran"
      assert_equal 0, locks.running
      assert free?
    ensure
      holder&.kill
    end

    should "count a hold as running until its block ends, raising or not, nested or not" do
      running = -> { ProjectionVersion.send(:session_locks).running }

      assert_raises(RuntimeError) do
        ProjectionVersion.with_operation_lock("some/projection") do
          ProjectionVersion.unless_rebuilding("other/projection") { assert_equal 2, running.call }
          assert_equal 1, running.call
          raise "the rebuild fails"
        end
      end

      assert_equal 0, running.call
      assert free?
    end

    should "keep a transaction that goes back to the pool with a lock, and report it once" do
      reports = capture_error_reports(ProjectionVersion::CheckedInMidHold) do
        ActiveRecord::Base.transaction(joinable: false) do
          ProjectionVersion.take_session_locks(@key)
          ActiveRecord::Base.connection.execute("CREATE TEMP TABLE kept (id integer)")
          ActiveRecord::Base.connection_pool.release_connection

          assert ActiveRecord::Base.connection.transaction_open?, "closing the connection rolled the transaction back"
        end
      end

      assert_equal 1, reports.size
      assert_equal 0, ActiveRecord::Base.connection.select_value("SELECT count(*) FROM kept")
      ActiveRecord::Base.connection_pool.release_connection
      assert free?
    end

    should "keep a pinned connection and its lock open, letting go once it is unpinned" do
      pool = ActiveRecord::Base.connection_pool
      pool.pin_connection!(true)
      ProjectionVersion.take_session_locks(@key)

      pool.release_connection
      assert held?(@key), "a connection a test pins went back to the pool"

      pool.unpin_connection!
      assert free?
    end

    should "find the connection still in use as the pool checks it in" do
      seen = nil
      pool = ActiveRecord::Base.connection_pool
      ProjectionVersion.unless_rebuilding("some/projection") { }
      idle = pool.stat[:idle]
      original = ProjectionVersion.method(:let_go_at_checkin)
      watching = lambda do |adapter|
        seen = [ adapter.in_use?.present?, pool.stat[:idle] ]
        original.call(adapter)
      end

      ProjectionVersion.stub(:let_go_at_checkin, watching) { pool.release_connection }

      assert_equal [ true, idle ], seen
      assert_equal idle + 1, pool.stat[:idle]
    end
  end

  private

  # Loses the guard's connection inside its block, so its unlock finds it
  # gone and the thread has no other to check out.
  def assert_caller_failure_survives_lost_connection(keys, shared: true, &guard)
    gone = false
    checkout = lambda do
      raise ActiveRecord::ConnectionTimeoutError, "could not obtain a connection from the pool" if gone

      @connection
    end
    original = @connection.method(:select_value)
    query = lambda do |*args, **kwargs|
      raise ActiveRecord::ConnectionNotEstablished, "the connection is gone" if gone

      original.call(*args, **kwargs)
    end

    begin
      reports = capture_error_reports(ActiveRecord::ConnectionNotEstablished) do
        ProjectionVersion.stub(:connection, checkout) do
          @connection.stub(:select_value, query) do
            error = assert_raises(RuntimeError) do
              guard.call do
                gone = true
                raise "the caller's failure"
              end
            end
            assert_equal "the caller's failure", error.message
          end
        end
      end
    ensure
      ProjectionVersion.release_session_locks(keys, shared:)
    end

    assert_equal 1, reports.size
    keys.each { |key| assert free?(key) }
  end

  # Fails the unlock as a statement timeout would, on a live connection,
  # until the block ends.
  def failing_unlocks(times, key: nil, error: ActiveRecord::StatementInvalid, &)
    left = times
    original = @connection.method(:select_value)
    failing = lambda do |sql, *args, **kwargs|
      if sql.include?("pg_advisory_unlock_shared") && (key.nil? || sql.include?("(#{key})")) && left.positive?
        left -= 1
        raise error, "canceling statement due to statement timeout"
      end
      original.call(sql, *args, **kwargs)
    end
    @connection.stub(:select_value, failing, &)
  end

  # Another thread can check a connection in between the test's checkin and
  # this checkout, as the pool's reaper does for a dead thread, so the pool
  # need not hand the test's own connection back first.
  def next_checkin(pool, connection)
    taken = []
    taken << pool.checkout until taken.last.equal?(connection) || taken.size >= pool.size
    assert_same connection, taken.last, "the pool never handed back the hold's connection"
  ensure
    taken.reverse_each { pool.checkin(it) }
  end

  # Postgres frees a closed connection's locks once its backend exits.
  def free?(key = @key)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
    loop do
      if @other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0) == "t"
        @other.exec("SELECT pg_advisory_unlock(#{key})")
        return true
      end
      return false if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.05
    end
  end

  def held?(key)
    return true if @other.exec("SELECT pg_try_advisory_lock(#{key})").getvalue(0, 0) == "f"

    @other.exec("SELECT pg_advisory_unlock(#{key})")
    false
  end
end
