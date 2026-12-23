# frozen_string_literal: true

require "test_helper"

class ProjectionSessionLocksTest < ActiveSupport::TestCase
  should "wrap the pool's release_connection, which still takes one optional lease" do
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool
    rails = pool.instance_method(:release_connection).super_method

    assert_includes pool.ancestors, ProjectionSessionLocks::KeepsHeldConnection
    assert_equal pool, rails&.owner
    assert_equal [ [ :opt, :existing_lease ] ], rails.parameters
  end

  should "find the pool's internals a hold relies on, with the arguments it passes" do
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool

    %i[active_connection discarded?].each do |name|
      assert pool.public_method_defined?(name), "ConnectionPool##{name} is gone"
      assert_empty pool.instance_method(name).parameters, "ConnectionPool##{name} takes arguments"
    end
    assert_equal [ [ :req, :conn ] ], pool.instance_method(:checkin).parameters
  end

  should "find the adapter's internals a hold relies on, and the context its owner is" do
    adapter = ActiveRecord::ConnectionAdapters::AbstractAdapter

    %i[pinned owner transaction_manager throw_away!].each do |name|
      assert adapter.public_method_defined?(name), "AbstractAdapter##{name} is gone"
      assert_empty adapter.instance_method(name).parameters, "AbstractAdapter##{name} takes arguments"
    end
    assert_includes adapter.__callbacks.keys, :checkin
    assert_equal ActiveSupport::IsolatedExecutionState.context, ActiveRecord::Base.connection.owner
    assert_same ActiveRecord::Base.connection.transaction_manager.current_transaction, ActiveRecord::Base.connection.current_transaction
  end

  should "leave a test's pinned connection leased at its checkin" do
    pool = ActiveRecord::Base.connection_pool
    connection = ActiveRecord::Base.connection

    assert connection.pinned
    pool.checkin(connection)

    assert connection.in_use?
  end

  should "find the transaction stack a hold reads, each entry answering joinable?" do
    connection = ActiveRecord::Base.connection

    connection.transaction(requires_new: true) do
      stack = connection.transaction_manager.instance_variable_get(:@stack)

      assert_kind_of Array, stack
      assert stack.all? { it.respond_to?(:joinable?) }
      assert_includes stack, connection.current_transaction
    end
  end

  should "run a transaction's callbacks once its outermost joinable transaction ends, and refuse them once it has" do
    connection = ActiveRecord::Base.connection
    calls = []
    inner = nil

    connection.transaction(requires_new: true) do
      connection.transaction(requires_new: true) do
        inner = connection.current_transaction
        inner.after_commit { calls << :committed }
        inner.after_rollback { calls << :rolled_back }
      end
      calls << :inner_ended
    end

    assert_equal %i[inner_ended committed], calls
    assert_raises(ActiveRecord::ActiveRecordError) { inner.after_commit { calls << :late } }
    assert_raises(ActiveRecord::ActiveRecordError) { inner.after_rollback { calls << :late } }
  end

  should "find the executor's release hook with the argument Rails passes" do
    hooks = ActiveRecord::ConnectionAdapters::ConnectionPool::ExecutorHooks

    assert_equal [ [ :req, :_ ] ], hooks.method(:complete).parameters
  end

  should "run the checkin callback when the pool's maintenance hands a connection back" do
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(ActiveRecord::Base.connection_pool.pool_config)
    connection = pool.checkout
    pool.checkin(connection)
    calls = []
    ProjectionVersion.stub(:let_go_at_checkin, ->(adapter) { calls << adapter }) do
      pool.send(:return_from_maintenance, pool.send(:checkout_for_maintenance, connection))
    end

    assert_equal [ connection ], calls
  ensure
    pool&.disconnect!
  end

  should "release a discarded pool's connection as Rails does" do
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(ActiveRecord::Base.connection_pool.pool_config)
    pool.discard!

    assert_nothing_raised { pool.release_connection }
  ensure
    pool&.disconnect!
  end
end
