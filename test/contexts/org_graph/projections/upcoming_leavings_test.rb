# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/projection_replay"

class OrgGraph::Projections::UpcomingLeavingsTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers

  ESPALIA = { provider: "espalia" }.freeze

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      @ada, @grace = create_list(:person, 2, tenant: @tenant)
      [ @ada, @grace ].each do |person|
        @handler.record_person(person.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        @handler.sync_person(person.id, **ESPALIA, effective_on: "2026-03-01", employment_status: "left")
      end
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  # Nothing in this release writes the upcoming-leaving events, so the tests publish them by hand.
  def hold(person, on, left_on)
    publish(person, OrgGraph::Events::UpcomingLeavingDateRecorded, effective_on: on, left_on:)
  end

  def drop(person, on, left_on)
    publish(person, OrgGraph::Events::UpcomingLeavingDateDropped, effective_on: on, left_on:, reason: "superseded")
  end

  def publish(person, event_class, **data)
    as_tenant do
      Rails.configuration.event_store.publish(
        event_class.new(data: { person_id: person.id, **ESPALIA, **data }, metadata: { tenant_id: @tenant.id }),
        stream_name: EventStreamNaming.person_stream(person.id)
      )
    end
  end

  def sync(person, on, status = "left", **dates)
    as_tenant { @handler.sync_person(person.id, **ESPALIA, effective_on: on, employment_status: status, **dates) }
  end

  def upcoming = as_tenant { OrgUpcomingLeaving.order(:left_on).pluck(:person_id, :left_on, :upcoming_since, :provider) }

  should "list a leaving date sent before its day, with the day it was sent" do
    hold(@ada, "2026-03-01", "2026-03-31")

    assert_equal [ [ @ada.id, Date.new(2026, 3, 31), Date.new(2026, 3, 1), "espalia" ] ], upcoming
  end

  should "keep one row a person, holding the latest date sent" do
    hold(@ada, "2026-03-01", "2026-03-31")
    hold(@ada, "2026-03-02", "2026-04-15")

    assert_equal [ [ @ada.id, Date.new(2026, 4, 15), Date.new(2026, 3, 2), "espalia" ] ], upcoming
  end

  should "list only the dates due on a day" do
    hold(@ada, "2026-03-01", "2026-03-31")
    hold(@grace, "2026-03-01", "2026-04-30")

    assert_equal [ @ada.id ], as_tenant { OrgUpcomingLeaving.due(Date.new(2026, 4, 29)).pluck(:person_id) }
  end

  context "removing the row" do
    setup { hold(@ada, "2026-03-01", "2026-03-31") }

    should "once the leaving moves" do
      sync(@ada, "2026-03-02", left_on: "2026-03-02")

      assert_empty upcoming
    end

    should "once the date is dropped" do
      drop(@ada, "2026-03-02", "2026-03-31")

      assert_empty upcoming
    end

    should "once they come back" do
      sync(@ada, "2026-03-02", "employed")

      assert_empty upcoming
    end

    should "once they are forgotten" do
      as_tenant { @handler.forget_person(@ada.id, effective_on: "2026-03-02", reason: "retention") }

      assert_empty upcoming
    end
  end

  context "rebuild contract" do
    should "reset! + replay produce identical read-model state, including the stable ids" do
      hold(@ada, "2026-03-01", "2026-03-31")
      hold(@ada, "2026-03-02", "2026-04-15")
      hold(@grace, "2026-03-01", "2026-03-20")
      sync(@grace, "2026-03-02", "employed")

      before = snapshot_read_models(OrgGraph::Projections::UpcomingLeavings, @tenant)
      assert_equal 1, before[:upcoming_leavings].size

      OrgGraph::Projections::UpcomingLeavings.reset!(tenant: @tenant)
      as_tenant { assert_equal 0, OrgUpcomingLeaving.count }
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::UpcomingLeavings, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::UpcomingLeavings, @tenant)
    end
  end
end
