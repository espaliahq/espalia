# frozen_string_literal: true

require "test_helper"
require_relative "../support/rebuild_lock"

class RebuildLockTest < ActiveSupport::TestCase
  include RebuildLock

  # A lock still held when the connection closes is freed only once the backend
  # exits, so the next test could find it taken (#223).
  should "release the rebuild's locks before closing its connection" do
    assert_equal [ 0 ], locks_at_close { while_rebuilding(create(:tenant), OrgGraph::Projections::Members) { } }
  end

  should "release a stream rebuild's lock before closing its connection" do
    stream = EventStreamNaming.person_development_stream(SecureRandom.uuid_v7, SecureRandom.uuid_v7, tenant: create(:tenant))

    assert_equal [ 0 ], locks_at_close { while_rebuilding_stream(stream) { } }
  end

  should "keep the test's own failure when a stream rebuild's unlock fails too" do
    stream = EventStreamNaming.person_development_stream(SecureRandom.uuid_v7, SecureRandom.uuid_v7, tenant: create(:tenant))
    error = assert_raises(RuntimeError) do
      with_failing_unlock { while_rebuilding_stream(stream) { raise "the test's failure" } }
    end

    assert_equal "the test's failure", error.message
  end

  should "keep the test's own failure when the unlock fails too" do
    error = assert_raises(RuntimeError) do
      with_failing_unlock { while_rebuilding(create(:tenant)) { raise "the test's failure" } }
    end

    assert_equal "the test's failure", error.message
  end

  should "keep the test's own failure when the unlock fails with something other than a PG error" do
    error = assert_raises(RuntimeError) do
      with_failing_unlock(IOError) { while_rebuilding(create(:tenant)) { raise "the test's failure" } }
    end
    assert_equal "the test's failure", error.message
  end

  should "raise a failed unlock when nothing else failed" do
    assert_raises(PG::ConnectionBad) { with_failing_unlock { while_rebuilding(create(:tenant)) { } } }
  end

  should "raise a failed unlock inside a rescue that already handled something else" do
    assert_raises(PG::ConnectionBad) do
      raise "handled before the rebuild"
    rescue RuntimeError
      with_failing_unlock { while_rebuilding(create(:tenant)) { } }
    end
  end

  private

  def locks_at_close(&)
    counts = []
    count_locks = ->(conn) { counts << advisory_locks_held_by(conn.backend_pid) }
    spy = Module.new do
      define_method(:close) do
        count_locks.call(self)
        super()
      end
    end
    connect = PG.method(:connect)

    PG.stub(:connect, ->(*args) { connect.call(*args).tap { it.singleton_class.prepend(spy) } }, &)
    counts
  end

  def with_failing_unlock(error = PG::ConnectionBad, &)
    failing_unlock = Module.new do
      define_method(:exec) do |sql, &block|
        raise error, "server closed the connection" if sql.include?("unlock_all")

        super(sql, &block)
      end
    end
    connect = PG.method(:connect)

    PG.stub(:connect, ->(*args) { connect.call(*args).tap { it.singleton_class.prepend(failing_unlock) } }, &)
  end

  def advisory_locks_held_by(pid)
    ActiveRecord::Base.connection.select_value(
      "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted AND pid = #{Integer(pid)}"
    )
  end
end
