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

  should "find the other Rails internals a hold relies on, with the arguments it passes" do
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool

    assert_equal [ [ :req, :conn ] ], pool.instance_method(:remove).parameters
    assert pool.public_method_defined?(:discarded?)
    assert ActiveRecord::ConnectionAdapters::AbstractAdapter.public_method_defined?(:pinned)
  end

  should "release a discarded pool's connection as Rails does" do
    pool = ActiveRecord::ConnectionAdapters::ConnectionPool.new(ActiveRecord::Base.connection_pool.pool_config)
    pool.discard!

    assert_nothing_raised { pool.release_connection }
  ensure
    pool&.disconnect!
  end
end
