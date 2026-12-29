# frozen_string_literal: true

require "test_helper"

class OrgGraph::MembershipCapAggregateTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  setup do
    @aggregate = OrgGraph::PersonAggregate.new
    @unit = SecureRandom.uuid_v7
    @retirement = SecureRandom.uuid_v7
    @aggregate.record(SecureRandom.uuid_v7, **ESPALIA, effective_on: "2026-01-01", employment_status: "employed")
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-02-01")
  end

  should "lift an end no later than the day the person joined the unit again" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-14")

    assert lift
    assert_equal %w[2026-07-14 2026-07-10], moves.last.data.values_at(:effective_on, :was_on)
  end

  should "keep no end when the person joined the unit again between the cap and the day it would return to" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-14")

    assert_empty @aggregate.lift_membership_caps(@unit, capped_by_id: @retirement)
    assert_equal %w[2026-07-14 2026-07-10], moves.last.data.values_at(:effective_on, :was_on)
  end

  should "leave the end where it is when the person joined the unit again on the retirement day" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-10")

    assert_not lift
  end

  should "lift an end no later than the day before the person returned" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-08-31", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.leave(**ESPALIA, effective_on: "2026-07-15")
    @aggregate.return_to_work(**ESPALIA, effective_on: "2026-08-01")
    cap

    assert lift
    assert_equal "2026-07-31", moves.last.data[:effective_on]
  end

  should "lift only for the retirement that capped the end" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap

    assert_empty @aggregate.lift_membership_caps(@unit, capped_by_id: SecureRandom.uuid_v7)
    assert_not moves.any? { it.data[:changed_back_id] }
  end

  should "lift an end as far as a later period that has ended" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-12")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-13", ended_by_id: SecureRandom.uuid_v7)

    assert lift
    assert_equal %w[2026-07-12 2026-07-10], moves.last.data.values_at(:effective_on, :was_on)
  end

  should "keep the cap when the person joins and leaves the unit again, and lift up to the later period" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-14")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-20", ended_by_id: SecureRandom.uuid_v7)

    assert lift
    assert_equal %w[2026-07-14 2026-07-10], moves.last.data.values_at(:effective_on, :was_on)
  end

  should "leave an end that moved after the cap where it is" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    move_end(from: "2026-07-10", to: "2026-07-09")

    assert_not lift
  end

  should "cap and lift every period that ends after the retirement" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-08-01")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-08-20", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.cap_membership_end(@unit, on: "2026-07-10", capped_by_id: @retirement)

    assert_equal [ %w[2026-07-10 2026-07-15], %w[2026-08-01 2026-08-20] ], moves.map { it.data.values_at(:effective_on, :was_on) }
    assert_equal moves.map(&:event_id), @aggregate.latest_caps(@unit, capped_by_id: @retirement)

    assert_empty @aggregate.lift_membership_caps(@unit, capped_by_id: @retirement)
    assert_equal [ %w[2026-07-15 2026-07-10], %w[2026-08-20 2026-08-01] ], moves.last(2).map { it.data.values_at(:effective_on, :was_on) }
  end

  should "cap only the periods that end after the retirement" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-03-31", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-06-01")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap

    assert_equal %w[2026-07-10 2026-07-15], moves.sole.data.values_at(:effective_on, :was_on)
  end

  should "keep the unit's latest end when an earlier period's end moves" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-08-01")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-08-20", ended_by_id: SecureRandom.uuid_v7)
    move_end(from: "2026-07-15", to: "2026-07-12")

    error = assert_raises(RuntimeError) { @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-08-10") }
    assert_match "2026-08-20", error.message
  end

  should "count an end that would not move as kept, beside one that lifts" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-10")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-08-20", ended_by_id: SecureRandom.uuid_v7)
    cap
    first, second = moves.map(&:event_id)

    assert_equal [ first ], @aggregate.caps_kept(@unit, capped_by_id: @retirement)
    assert_equal [ first ], @aggregate.lift_membership_caps(@unit, capped_by_id: @retirement)
    assert_equal [ second ], moves.last(1).map { it.data[:changed_back_id] }
  end

  should "cap no end that falls on or before the retirement" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-10", ended_by_id: SecureRandom.uuid_v7)
    cap

    assert_empty moves
  end

  should "cap no end before the membership's last change" do
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-12", allocation: 0.5)
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap

    assert_equal %w[2026-07-12 2026-07-15], moves.sole.data.values_at(:effective_on, :was_on)
  end

  should "name the period whose end each cap and lift moves" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-08-01")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-08-20", ended_by_id: SecureRandom.uuid_v7)
    entries = @aggregate.unpublished_events.grep(OrgGraph::Events::MembershipSet).map(&:event_id)
    cap
    @aggregate.lift_membership_caps(@unit, capped_by_id: @retirement)

    assert_equal entries + entries, moves.map { it.data[:period_entered_by] }
  end

  should "move only the period an end move names when two end on one day" do
    first, second = periods_ending_on_one_day
    move_end(from: "2026-07-10", to: "2026-07-15", period_entered_by: second)

    assert_equal [ [ first, "2026-07-10" ], [ second, "2026-07-15" ] ], periods.map { it.values_at(:entered_by, :last) }
  end

  should "move the first period ending on the day it moves from when the end move names none" do
    first, second = periods_ending_on_one_day
    move_end(from: "2026-07-10", to: "2026-07-15")

    assert_equal [ [ first, "2026-07-15" ], [ second, "2026-07-10" ] ], periods.map { it.values_at(:entered_by, :last) }
  end

  should "move the period a cap moved when the end move changing it back names no period" do
    first, second = periods_ending_on_one_day
    cap = move_end(from: "2026-07-10", to: "2026-07-20", period_entered_by: second)
    move_end(from: "2026-07-10", to: "2026-07-20", period_entered_by: first)
    move_end(from: "2026-07-20", to: "2026-07-10", changed_back_id: cap.event_id)

    assert_equal [ [ first, "2026-07-20" ], [ second, "2026-07-10" ] ], periods.map { it.values_at(:entered_by, :last) }
  end

  should "move the first period ending on the day it moves from when the cap it changes back is unknown" do
    first, second = periods_ending_on_one_day
    move_end(from: "2026-07-10", to: "2026-07-15", changed_back_id: SecureRandom.uuid_v7)

    assert_equal [ [ first, "2026-07-15" ], [ second, "2026-07-10" ] ], periods.map { it.values_at(:entered_by, :last) }
  end

  should "name a period the fold carries in each end move, so none moves by its day" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-10", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-10")
    added = @aggregate.unpublished_events.to_a.last.event_id
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-10", changed_back_id: added)
    taken = @aggregate.unpublished_events.to_a.last.event_id
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-10", changed_back_id: taken)
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-10", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.cap_membership_end(@unit, on: "2026-07-05", capped_by_id: @retirement)
    @aggregate.lift_membership_caps(@unit, capped_by_id: @retirement)
    fold = OrgGraph::MembershipFold.new
    carried = []
    @aggregate.unpublished_events.select { OrgGraph::MembershipFold::EVENTS.include?(it.class) }.each do |event|
      if event.is_a?(OrgGraph::Events::MembershipEndMoved)
        carried << fold.periods.fetch(@unit).any? { it[:entered_by] == event.data[:period_entered_by] }
      end
      fold.apply(event)
    end

    assert_equal [ true, true ], carried
    assert_equal 2, fold.periods.fetch(@unit).count { it[:last] == "2026-07-10" }
  end

  should "refuse to move an end when it can't name the period" do
    assert_raises(RuntimeError) { @aggregate.send(:entered_by, @unit, "2026-07-10") }
  end

  private

  def periods_ending_on_one_day
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-10", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-10")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-10", ended_by_id: SecureRandom.uuid_v7)
    @aggregate.unpublished_events.grep(OrgGraph::Events::MembershipSet).map(&:event_id)
  end

  def periods = @aggregate.instance_variable_get(:@membership_fold).periods.fetch(@unit)

  def cap = @aggregate.cap_membership_end(@unit, on: "2026-07-10", capped_by_id: @retirement)

  def lift
    before = moves.size
    @aggregate.lift_membership_caps(@unit, capped_by_id: @retirement)
    moves.size > before
  end

  def move_end(from:, to:, **named)
    OrgGraph::Events::MembershipEndMoved.new(data: { person_id: @aggregate.instance_variable_get(:@person_id),
                                                     provider: "espalia", effective_on: to, unit_id: @unit, was_on: from, **named })
                                        .tap { @aggregate.apply(it) }
  end

  def moves = @aggregate.unpublished_events.grep(OrgGraph::Events::MembershipEndMoved)
end
