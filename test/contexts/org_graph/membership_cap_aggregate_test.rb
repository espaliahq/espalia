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

  should "lift an end no later than two days before the person joined the unit again" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-14")

    assert lift
    assert_equal %w[2026-07-12 2026-07-10], moves.last.data.values_at(:effective_on, :was_on)
  end

  should "leave the end where it is when the person joined the unit again the day after it" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-11")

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

    assert_not @aggregate.lift_membership_cap(@unit, capped_by_id: SecureRandom.uuid_v7)
  end

  should "leave an end that moved after the cap where it is" do
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-15", ended_by_id: SecureRandom.uuid_v7)
    cap
    @aggregate.set_membership(@unit, **ESPALIA, effective_on: "2026-07-12")
    @aggregate.end_membership(@unit, **ESPALIA, effective_on: "2026-07-13", ended_by_id: SecureRandom.uuid_v7)

    assert_not lift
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

  private

  def cap = @aggregate.cap_membership_end(@unit, on: "2026-07-10", capped_by_id: @retirement)

  def lift = @aggregate.lift_membership_cap(@unit, capped_by_id: @retirement)

  def moves = @aggregate.unpublished_events.grep(OrgGraph::Events::MembershipEndMoved)
end
