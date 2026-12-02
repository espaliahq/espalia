# frozen_string_literal: true

require "test_helper"

# A sync starts by sharing the cut-over lock (PeopleCutover.hold_off), so the
# test asks for it from another connection, outside the cut-over's transaction.
class OrgGraph::PersonDevelopmentCutoverLockingTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current)
  end

  teardown { purge(@tenant) }

  should "keep a sync from starting until the cut-over commits" do
    cutover = OrgGraph::PersonDevelopmentCutover.new(@tenant)
    feed = cutover.method(:feed!)
    test = self
    during = nil
    cutover.define_singleton_method(:feed!) do |report|
      during = test.sync_could_start?
      feed.call(report)
    end

    assert cutover.run(apply: true).applied

    assert_equal false, during
    assert sync_could_start?
  end

  def sync_could_start?
    key = OrgGraph::PeopleCutover.lock_key(@tenant)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.select_value("SELECT pg_try_advisory_lock_shared(#{key})").tap do |taken|
          connection.select_value("SELECT pg_advisory_unlock_shared(#{key})") if taken
        end
      end
    end.value
  end
end
