# frozen_string_literal: true

require "test_helper"

# A sync writing a confirmed leaving and a void of that confirmation, on two
# connections, so each must wait on the other's committed row.
class Hris::ConfirmedLeavingRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  COUNTS = { "would_leave" => 2, "missing" => 2, "inactive" => 0, "employed" => 4 }.freeze

  class Adapter < Hris::BaseAdapter
    def provider_name = "hibob"

    def left_in_this_run?(_person_id) = true
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @people = Array.new(2) { SecureRandom.uuid_v7 }
    @confirmation = ActsAsTenant.with_tenant(@tenant) do
      create(:hris_leavings_confirmation, counts: COUNTS).tap { it.record_attempt!(correlation_id: "run-1") }
    end
  end

  teardown { purge(@tenant) unless @writers_unconfirmed }

  should "let a void wait while a leaving is written, then settle it as attempted with that leaving counted" do
    write = -> { writer.send(:write_confirmed_leaving, @people.first) { TwoConnectionRace::Midway.reached!(:leaving_written) || 1 } }

    assert_equal %i[committed committed],
                 race_midway(first: write, second: -> { HrisLeavingsConfirmation.void_pending! }, at: :leaving_written)

    @confirmation.reload
    assert_equal "attempted", @confirmation.outcome
    assert_equal COUNTS.merge("would_leave" => 1, "missing" => 1), @confirmation.attempts.sole["written"]
  end

  should "write no leaving, and count none, once a void that went first commits" do
    adapter = writer
    calls = 0
    write = -> { adapter.send(:write_confirmed_leaving, @people.first) { calls += 1 } }

    assert_equal %i[committed committed], race(first: -> { HrisLeavingsConfirmation.void_pending! }, second: write)

    assert_equal 0, calls
    assert adapter.send(:confirmed_leavings_withdrawn?)
    assert_nil @confirmation.reload.attempts.sole["written"]
  end

  should "make a second run wait while the first writes a leaving, so neither raises a shared lock and deadlocks" do
    ActsAsTenant.with_tenant(@tenant) { @confirmation.record_attempt!(correlation_id: "run-2") }
    first = -> { writer.send(:write_confirmed_leaving, @people.first) { TwoConnectionRace::Midway.reached!(:leaving_written) || 1 } }
    second = -> { writer("run-2").send(:write_confirmed_leaving, @people.last) { 1 } }

    assert_equal %i[committed committed], race_midway(first:, second:, at: :leaving_written)

    one = COUNTS.merge("would_leave" => 1, "missing" => 1)
    assert_equal [ one, one ], @confirmation.reload.attempts.pluck("written")
  end

  should "let a held run void the confirmation and clear the rows while a confirmed leaving clears its row, without a deadlock" do
    row = ActsAsTenant.with_tenant(@tenant) do
      create(:hris_sync_issue, kind: "leaving_unwritten", unit_id: nil, person_id: @people.first)
    end
    left = OrgGraph::Events::PersonLeft.new(data: { person_id: @people.first }, metadata: { tenant_id: @tenant.id })
    write = lambda do
      writer.send(:write_confirmed_leaving, @people.first) do
        TwoConnectionRace::Midway.reached!(:confirmation_locked)
        OrgGraph::SyncHandlers::UnwrittenLeavingClear.new.call(left)
        1
      end
    end
    hold = -> { HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 3, missing: 3, inactive: 0, employed: 4, people_digest: "e") }

    assert_equal %i[committed committed], race_midway(first: write, second: hold, at: :confirmation_locked)

    assert_equal "attempted", @confirmation.reload.outcome
    assert_not HrisSyncIssue.unscoped.exists?(row.id)
  end

  private

  def writer(correlation_id = "run-1")
    Adapter.new(@tenant, correlation_id:).tap do |adapter|
      adapter.instance_variable_set(:@confirmed_leavings, [ @confirmation, COUNTS.dup, { missing: @people, inactive: [] } ])
    end
  end
end
