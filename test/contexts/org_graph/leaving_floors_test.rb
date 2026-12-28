# frozen_string_literal: true

require "test_helper"

# The floors a leaving holds in the person aggregate, whoever calls it, and the
# return floor it leaves to the handler.
class OrgGraph::LeavingFloorsTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      @ada = create(:person, tenant: @tenant)
      @handler.record_person(@ada.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
      @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

  def refused(&) = assert_raises(RuntimeError) { as_tenant(&) }.message

  should "hold a sync's return before a leaving still ahead for an admin, keeping them left, and yield its date" do
    held = nil
    written = as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-20", employment_status: "employed") { |_, on| held = on } }

    assert person.left?
    assert_equal Date.new(2026, 4, 30), person.left_on
    assert_equal [ Date.new(2026, 4, 20), Date.new(2026, 4, 30) ], held
    assert_equal 0, written
  end

  should "hold no return the sync sends on the leaving's day, which cancels the leaving" do
    held = :unset
    as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-30", employment_status: "employed") { |_, on| held = on } }

    assert_not person.left?
    assert_nil held
  end

  should "write the return a later sync sends once its date is past the leaving, and hold nothing" do
    held = :unset
    as_tenant do
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-20", employment_status: "employed")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-05-04", employment_status: "employed") { |_, on| held = on }
    end

    assert_equal Date.new(2026, 5, 4), person.returned_on
    assert_nil held
  end

  should "let a sync move the leaving it reported after a stream's return before a leaving still ahead" do
    as_tenant do
      @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-20")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-25", employment_status: "left", left_on: "2026-04-25")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-26", employment_status: "left", left_on: "2026-04-26")
    end

    assert_equal Date.new(2026, 4, 26), person.left_on
  end

  should "let a leave repeating a sync's leaving below the marking floor write nothing" do
    as_tenant do
      @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-20")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-25", employment_status: "left", left_on: "2026-04-25")
    end
    aggregate = person
    assert_raises(RuntimeError) { aggregate.leave(**ESPALIA, effective_on: "2026-04-24") }

    aggregate.leave(**ESPALIA, effective_on: "2026-04-25")

    assert_empty aggregate.unpublished_events.to_a
  end

  should "let a sync resend a leaving before the start of someone first recorded as left, on every run" do
    grace = as_tenant { create(:person, tenant: @tenant) }
    as_tenant do
      @handler.sync_person(grace.id, **ESPALIA, effective_on: "2026-04-30", employment_status: "left",
                                                started_on: "2025-06-01", left_on: "2026-04-30")
      2.times do
        @handler.sync_person(grace.id, **ESPALIA, effective_on: "2026-05-04", employment_status: "left",
                                                  started_on: "2025-06-01", left_on: "2025-05-01")
      end
    end

    assert_equal Date.new(2026, 4, 30), as_tenant { OrgGraph::Repository.new.load_person(grace.id) }.left_on
  end

  context "a leaving after a return" do
    setup { as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01") } }

    should "refuse a leaving more than a day before the return, naming the earliest date" do
      assert_equal "They returned on 2026-06-01, so the earliest leaving date is 2026-05-31",
                   refused { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-30") }
      assert_equal Date.new(2026, 6, 1), person.returned_on
    end

    should "let a leaving the day before the return replace it, as a marking does" do
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31") }

      assert_equal Date.new(2026, 5, 31), person.left_on
      assert_nil person.returned_on
    end

    should "let a leaving go before the leaving a withdrawn return had followed when it ended no membership, down to the start" do
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31") }

      assert_equal "They started on 2025-06-01, the earliest leaving date",
                   refused { @handler.leave(@ada.id, **ESPALIA, effective_on: "2025-05-31") }
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-29") }
      assert_equal Date.new(2026, 4, 29), person.left_on
    end
  end
end
