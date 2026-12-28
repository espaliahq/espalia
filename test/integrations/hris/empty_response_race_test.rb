# frozen_string_literal: true

require "test_helper"

# Two syncs at once, so each must see the other's committed rows.
class Hris::EmptyResponseRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  class Adapter < Hris::BaseAdapter
    def provider_name = "hibob"
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(@tenant) do
      3.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
    end
  end

  teardown { purge(@tenant) unless @writers_unconfirmed }

  should "record one hold when two empty responses with no hold yet cross, the second updating the first's row" do
    empty_response = -> { Adapter.new(@tenant).send(:record_empty_response) }

    assert_equal %i[committed committed], race(first: empty_response, second: empty_response)

    ActsAsTenant.with_tenant(@tenant) do
      issue = HrisSyncIssue.where(kind: "leavings_held").sole
      assert issue.returned_nobody?
      assert_equal({ "would_leave" => 3, "missing" => 3, "inactive" => 0, "employed" => 3 }, issue.counts.slice(*HrisSyncIssue::HELD_COUNTS))
    end
  end
end
