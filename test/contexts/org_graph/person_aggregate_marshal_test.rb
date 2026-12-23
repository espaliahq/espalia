# frozen_string_literal: true

require "test_helper"

# A corrected return refuses by folding a Marshal copy of the aggregate, so a
# default-proc hash, a mutex or a proc in its state would break the refusal.
# AggregateRoot leaves its version and unstored events out of the copy itself.
class OrgGraph::PersonAggregateMarshalTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  def handled = OrgGraph::PersonAggregate.instance_variable_get(:@on_methods).keys.map(&:to_s).sort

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
      -> { person.forget(effective_on: "2026-06-01", reason: "retention") }
    ]

    steps.each_with_index do |step, i|
      step.call
      copy = Marshal.load(Marshal.dump(person))
      assert_equal Marshal.dump(state(person)), Marshal.dump(state(copy)), "after step #{i + 1}"
    end

    assert_empty handled - person.unpublished_events.map { it.class.name }.uniq
  end
end
