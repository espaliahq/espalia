# frozen_string_literal: true

require "test_helper"

# What a failed mirror group puts back. A group commits for real here, so the
# test runs outside a transaction of its own.
class Hris::LevelMirrorGroupTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant)
    @result = { errors: [], split_units: [], units_in_structures: [], org_graph_events: 0 }
    @mirror = Hris::LevelMirror.new(provider: "hibob", catalogue: [], readings: {}, result: @result, levels: [], today: Date.new(2026, 11, 13))
    @mirror.instance_variable_set(:@parent_ids, {})
    @mirror.instance_variable_set(:@read_parents, Set["read before"])
  end

  teardown { purge(@tenant) }

  should "leave the parents read as it found them when a group is undone" do
    ActsAsTenant.with_tenant(@tenant) do
      @mirror.send(:in_group, unit: "work.department/t1") do
        @mirror.instance_variable_get(:@read_parents) << "read in the group"
        @mirror.send(:counted)
        raise ActiveRecord::LockWaitTimeout, "lock timed out"
      end
    end

    assert_equal Set["read before"], @mirror.instance_variable_get(:@read_parents)
    assert_equal 0, @result[:org_graph_events]
    assert_equal [ { unit: "work.department/t1", error: "lock timed out" } ], @result[:errors]
  end

  should "keep the tally of a group that committed before a later error" do
    ActsAsTenant.with_tenant(@tenant) do
      @mirror.send(:in_group, unit: "work.department/t1") do
        @mirror.instance_variable_get(:@read_parents) << "read in the group"
        @mirror.send(:counted)
        ActiveRecord::Base.current_transaction.after_commit { raise "failed after the commit" }
      end
    end

    assert_equal Set["read before", "read in the group"], @mirror.instance_variable_get(:@read_parents)
    assert_equal 1, @result[:org_graph_events]
    assert_equal [ { unit: "work.department/t1", error: "failed after the commit" } ], @result[:errors]
  end
end
