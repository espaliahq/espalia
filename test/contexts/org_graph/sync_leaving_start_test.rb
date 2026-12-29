# frozen_string_literal: true

require "test_helper"

# A leaving a sync sends is held to the earliest start the person's stream has
# recorded, whatever floor the stream's state leaves; an admin's marking keeps its own.
class OrgGraph::SyncLeavingStartTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @ada = as_tenant { create(:person, tenant: @tenant) }
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

  def sync(on, status, **facts) = as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: on, employment_status: status, **facts) }

  # A start ahead of the day it was recorded, which leaves no start floor once they leave before it.
  def hire_with_start_ahead = sync("2026-10-01", "employed", started_on: "2026-11-20")

  def left_before_start_ahead
    hire_with_start_ahead
    sync("2026-11-01", "left", left_on: "2026-11-01")
  end

  # An upcoming date as a stream written before this floor could hold it.
  def hold(left_on)
    as_tenant do
      Rails.configuration.event_store.publish(
        OrgGraph::Events::UpcomingLeavingDateRecorded.new(data: { person_id: @ada.id, **ESPALIA, effective_on: "2026-11-02", left_on: },
                                                         metadata: { tenant_id: @tenant.id }),
        stream_name: EventStreamNaming.person_stream(@ada.id)
      )
    end
  end

  def apply(today) = as_tenant { @handler.apply_upcoming_leaving(@ada.id, today: Date.parse(today)) }

  context "a sync moving someone to left" do
    should "date a leaving before every recorded start on the sync's day" do
      hire_with_start_ahead
      sync("2026-11-01", "left", left_on: "2026-10-15")

      assert_equal Date.new(2026, 11, 1), person.left_on
    end

    should "date a hire's dropout before their recorded start on the sync's day" do
      sync("2026-10-01", "pending", started_on: "2027-01-10")
      sync("2026-12-29", "left", left_on: "2026-11-01")

      assert_equal Date.new(2026, 12, 29), person.left_on
    end

    should "keep the date a sync sends on or after the earliest recorded start" do
      sync("2025-06-01", "employed", started_on: "2025-06-01")
      sync("2026-04-30", "left", left_on: "2026-03-31")

      assert_equal Date.new(2026, 3, 31), person.left_on
    end

    should "keep the date a sync sends for someone with no recorded start" do
      sync("2025-06-01", "employed")
      sync("2026-04-30", "left", left_on: "2025-01-01")

      assert_equal Date.new(2025, 1, 1), person.left_on
    end
  end

  context "a sync correcting a leaver's date" do
    should "ignore a date before every recorded start" do
      left_before_start_ahead

      assert_equal 0, sync("2026-11-02", "left", left_on: "2026-09-01")
      assert_equal Date.new(2026, 11, 1), person.left_on
    end

    should "hold no later date before every recorded start, and drop one it held" do
      left_before_start_ahead
      as_tenant { OrgGraph::Repository.new.with_person(@ada.id) { it.match_status("left", **ESPALIA, effective_on: "2026-11-02", left_on: "2026-11-25") } }

      sync("2026-11-03", "left", left_on: "2026-11-10")

      assert_nil person.upcoming_leaving
      assert_equal Date.new(2026, 11, 1), person.left_on
    end

    should "still correct a date on or after the earliest recorded start" do
      sync("2025-06-01", "employed", started_on: "2025-06-01")
      sync("2026-04-30", "left", left_on: "2026-04-30")
      sync("2026-05-01", "left", left_on: "2026-03-31")

      assert_equal Date.new(2026, 3, 31), person.left_on
    end
  end

  context "the hourly job applying a held date" do
    setup { left_before_start_ahead }

    should "refuse a held date before every recorded start" do
      hold("2026-11-10")

      assert_equal :refused, apply("2026-11-10")
      assert_equal Date.new(2026, 11, 1), person.left_on
      assert_nil person.upcoming_leaving
    end

    should "apply a held date on or after the earliest recorded start" do
      hold("2026-11-25")

      assert_equal :applied, apply("2026-11-25")
      assert_equal Date.new(2026, 11, 25), person.left_on
    end
  end

  context "an admin's marking" do
    should "keep the floors it had, whatever start a sync's leaving is held to" do
      left_before_start_ahead
      marked = person
      marked.mark_leaving(provider: "espalia", effective_on: "2026-09-01", today: "2026-11-02")

      assert_equal [ OrgGraph::Events::PersonLeft, "2026-09-01" ], marked.unpublished_events.to_a.last.then { [ it.class, it.data[:effective_on] ] }

      started = OrgGraph::PersonAggregate.new
      started.record(SecureRandom.uuid_v7, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
      started.leave(**ESPALIA, effective_on: "2026-04-30")
      assert_raises(RuntimeError, match: /They started on 2025-06-01, the earliest leaving date/) do
        started.mark_leaving(provider: "espalia", effective_on: "2025-01-01", today: "2026-05-01")
      end
    end
  end
end
