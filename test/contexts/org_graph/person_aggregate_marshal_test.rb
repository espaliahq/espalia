# frozen_string_literal: true

require "test_helper"

# A corrected return refuses by folding a Marshal copy of the aggregate, so a
# default-proc hash, a mutex or a proc in its state would break the refusal.
# AggregateRoot leaves its version and unstored events out of the copy itself.
class OrgGraph::PersonAggregateMarshalTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  def handled = OrgGraph::PersonAggregate.instance_variable_get(:@on_methods).keys.map(&:to_s).sort

  # Nothing in this release writes the upcoming-leaving events, so the test applies them by hand.
  def upcoming(event_class, **data)
    event_class.new(data: { person_id: SecureRandom.uuid_v7, **ESPALIA, effective_on: Date.new(2026, 6, 1), **data })
  end

  def state(aggregate) = aggregate.instance_variables.to_h { [ it, aggregate.instance_variable_get(it) ] }.except(:@unpublished_events, :@version)

  should "round-trip through Marshal after every kind of event it handles" do
    person = OrgGraph::PersonAggregate.new
    unit, other = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    retirement = SecureRandom.uuid_v7
    steps = [
      -> { person.record(SecureRandom.uuid_v7, **ESPALIA, effective_on: "2026-01-01", employment_status: "pending", started_on: "2026-01-01") },
      -> { person.join(**ESPALIA, effective_on: "2026-01-01") },
      -> { person.change_title("Engineer", **ESPALIA, effective_on: "2026-01-02") },
      -> { person.change_level("L3", **ESPALIA, effective_on: "2026-01-02") },
      -> { person.change_manager(SecureRandom.uuid_v7, **ESPALIA, effective_on: "2026-01-02") },
      -> { person.change_cost_centre("CC-100", **ESPALIA, effective_on: "2026-01-02") },
      -> { person.change_site(site: "Melbourne", country: "Australia", **ESPALIA, effective_on: "2026-01-02") },
      -> { person.change_employment(fte: 0.6, employment_type: "Part time", **ESPALIA, effective_on: "2026-01-02") },
      -> { person.set_membership(unit, **ESPALIA, effective_on: "2026-01-02") },
      -> { person.confirm_fact("title", confirmed_by_id: SecureRandom.uuid_v7, effective_on: "2026-02-01") },
      -> { person.move_membership(unit, other, effective_on: "2026-02-01") },
      -> { person.end_membership(other, **ESPALIA, effective_on: "2026-03-15") },
      -> { person.cap_membership_end(other, on: "2026-03-01", capped_by_id: retirement) },
      -> { person.change_start_date("2025-12-01", **ESPALIA, today: "2026-03-01") },
      -> { person.leave(**ESPALIA, effective_on: "2026-04-01") },
      -> { person.return_to_work(**ESPALIA, effective_on: "2026-05-01") },
      -> { person.return_to_work(**ESPALIA, effective_on: "2026-05-02") },
      -> { person.leave(**ESPALIA, effective_on: "2026-05-31") },
      -> { person.apply(upcoming(OrgGraph::Events::UpcomingLeavingDateRecorded, left_on: "2026-06-30")) },
      -> { person.apply(upcoming(OrgGraph::Events::UpcomingLeavingDateDropped, left_on: "2026-06-30", reason: "superseded")) },
      -> { person.apply(upcoming(OrgGraph::Events::UpcomingLeavingDateRecorded, left_on: "2026-07-31")) },
      -> { person.forget(effective_on: "2026-06-01", reason: "retention") }
    ]

    steps.each_with_index do |step, i|
      step.call
      copy = Marshal.load(Marshal.dump(person))
      assert_equal Marshal.dump(state(person)), Marshal.dump(state(copy)), "after step #{i + 1}"
    end

    assert_empty handled - person.unpublished_events.map { it.class.name }.uniq
  end

  should "leave the aggregate as it was after trying a start on its copy, and hold the start once" do
    person = OrgGraph::PersonAggregate.new
    person.record(SecureRandom.uuid_v7, **ESPALIA, effective_on: "2026-01-01", employment_status: "left", started_on: "2026-01-01",
                                        left_on: "2026-02-01")
    person.return_to_work(**ESPALIA, effective_on: "2026-03-01")
    person.set_membership(SecureRandom.uuid_v7, **ESPALIA, effective_on: "2026-01-15")
    person.return_to_work(**ESPALIA, effective_on: "2026-02-01")
    before, events = Marshal.dump(state(person)), person.unpublished_events.to_a

    error = assert_raises(RuntimeError) { person.change_start_date("2026-01-20", **ESPALIA, today: "2026-04-01") }
    assert_match "a membership on 2026-01-15 was recorded under the return", error.message
    assert_equal before, Marshal.dump(state(person))
    assert_equal events, person.unpublished_events.to_a

    person.change_start_date("2026-01-10", **ESPALIA, today: "2026-04-01")
    starts = person.unpublished_events.to_a.drop(events.size)
    assert_equal [ OrgGraph::Events::StartDateChanged ], starts.map(&:class)
    assert_equal 1, person.unpublished_events.count { it.event_id == starts.first.event_id }
    assert_equal "2026-01-10", person.recorded_start.iso8601
  end
end
