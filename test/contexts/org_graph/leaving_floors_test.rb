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

  should "let a sync's return before a leaving still ahead cancel it, as the aggregate holds no return floor" do
    as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-20", employment_status: "employed") }

    assert_not person.left?
    assert_equal Date.new(2026, 4, 20), person.returned_on
  end

  should "let a sync move the leaving it reported after its return before a leaving still ahead" do
    as_tenant do
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-20", employment_status: "employed")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-25", employment_status: "left", left_on: "2026-04-25")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-26", employment_status: "left", left_on: "2026-04-26")
    end

    assert_equal Date.new(2026, 4, 26), person.left_on
  end

  should "let a leave repeating a sync's leaving write nothing, the leaving ahead no floor once the return cancelled it" do
    as_tenant do
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-20", employment_status: "employed")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-04-25", employment_status: "left", left_on: "2026-04-25")
    end
    assert_nothing_raised { person.leave(**ESPALIA, effective_on: "2026-04-24") }
    aggregate = person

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

  context "a leaving that withdraws a return whose start was recorded while they were away" do
    setup do
      as_tenant do
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-06-01", **ESPALIA, today: "2026-05-10") }
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-08-31")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31")
      end
    end

    should "settle the recorded start to the one History shows" do
      assert_equal Date.new(2025, 6, 1), person.recorded_start
      assert_equal person.shown_start, person.recorded_start
      assert_not person.left_before_held_start?
    end

    should "bring the start back with the return a later leaving restores" do
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-07-15") }

      assert_equal Date.new(2026, 6, 1), person.returned_on
      assert_equal Date.new(2026, 6, 1), person.recorded_start
    end
  end

  context "a leaving after a return whose time back starts later (#1178)" do
    setup do
      as_tenant do
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-07-01", **ESPALIA, today: "2026-11-01") }
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-08-31")
      end
    end

    should "refuse a leaving inside the time back before its start, naming the date that withdraws the return" do
      assert_match "A leaving on 2026-05-31 withdraws the return instead",
                   refused { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-06-15") }
      assert_equal Date.new(2026, 8, 31), person.left_on
    end

    should "let a leaving the day before the return withdraw it" do
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31") }

      assert_equal Date.new(2026, 5, 31), person.left_on
      assert_nil person.returned_on
    end

    should "settle the start recorded in the time back to the one History shows once a leaving withdraws its return" do
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31") }

      assert_equal Date.new(2025, 6, 1), person.recorded_start
      assert_equal person.shown_start, person.recorded_start
      assert_not person.left_before_held_start?
    end

    should "keep the withdrawn time back's start out of the next return" do
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-12-01")
      end

      assert_equal Date.new(2025, 6, 1), person.recorded_start
      assert_not person.left_before_held_start?
    end

    should "bring the time back's start back with the return a later leaving restores" do
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-07-15")
      end

      assert_equal Date.new(2026, 6, 1), person.returned_on
      assert_equal Date.new(2026, 7, 1), person.recorded_start
      assert_equal person.shown_start, person.recorded_start
    end

    should "keep returns in date order across a corrected return, a withdrawal and a restore" do
      as_tenant do
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-10-01")
        OrgGraph::Repository.new.with_person(@ada.id) { it.return_to_work(**ESPALIA, effective_on: "2026-09-20") }
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-09-19")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-11-15")
      end

      returns = person.instance_variable_get(:@returns).map { it.first.to_date }
      assert_equal [ Date.new(2026, 6, 1), Date.new(2026, 9, 20) ], returns
      assert_equal Date.new(2026, 11, 15), person.left_on
    end

    should "keep a start recorded after the time back's leaving when a later leaving withdraws the return" do
      as_tenant do
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-10-01", **ESPALIA, today: "2026-12-01") }
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31")
      end

      assert_nil person.returned_on
      assert_equal Date.new(2026, 10, 1), person.recorded_start
    end

    context "once a leaving withdraws the return (#1196)" do
      setup { as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31") } }

      should "refuse a leaving that would bring the return back inside its time back, naming its start" do
        assert_match "They returned on 2026-06-01 and their time back starts on 2026-07-01",
                     refused { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-06-15") }
        assert_equal Date.new(2026, 5, 31), person.left_on
        assert_nil person.returned_on
      end

      should "let a leaving on the time back's start bring the return back" do
        as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-07-01") }

        assert_equal Date.new(2026, 6, 1), person.returned_on
        assert_equal Date.new(2026, 7, 1), person.left_on
        assert_equal Date.new(2026, 7, 1), person.shown_start
      end

      should "keep a start recorded while the return is withdrawn through a restore and a second withdrawal" do
        as_tenant do
          OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2027-02-01", **ESPALIA, today: "2026-12-01") }
          @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-07-01")
          @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31")
        end

        assert_nil person.returned_on
        assert_equal Date.new(2027, 2, 1), person.recorded_start
      end

      should "keep a start recorded while the return is withdrawn once a leaving brings it back" do
        as_tenant do
          OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2027-02-01", **ESPALIA, today: "2026-12-01") }
          @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-07-01")
        end

        assert_equal Date.new(2026, 6, 1), person.returned_on
        assert_equal Date.new(2027, 2, 1), person.recorded_start
      end

      should "hold a sync's leaving inside the time back at the leaving that withdrew the return" do
        as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "left", left_on: "2026-06-15") }

        assert_equal Date.new(2026, 5, 31), person.left_on
        assert_nil person.returned_on
        assert_equal Date.new(2026, 5, 31), person.leaving_held_from("2026-06-15", today: "2026-09-01")
      end
    end

    should "hold a sync's leaving inside the time back at the leaving it holds, whatever start is recorded since" do
      as_tenant { OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-10-01", **ESPALIA, today: "2026-11-01") } }
      as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "left", left_on: "2026-06-15") }

      assert_equal Date.new(2026, 8, 31), person.left_on
      assert_equal Date.new(2026, 6, 1), person.returned_on
    end
  end
end
