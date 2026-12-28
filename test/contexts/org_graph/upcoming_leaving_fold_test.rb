# frozen_string_literal: true

require "test_helper"

class OrgGraph::UpcomingLeavingFoldTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze
  UPCOMING_EVENTS = [ OrgGraph::Events::UpcomingLeavingDateRecorded, OrgGraph::Events::UpcomingLeavingDateDropped ].freeze

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @ada = as_tenant { create(:person, tenant: @tenant) }
    as_tenant do
      @handler.record_person(@ada.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-03-01", employment_status: "left")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def publish(event_class, **data)
    as_tenant do
      Rails.configuration.event_store.publish(
        event_class.new(data: { person_id: @ada.id, **ESPALIA, **data }, metadata: { tenant_id: @tenant.id }),
        stream_name: EventStreamNaming.person_stream(@ada.id)
      )
    end
  end

  def hold = publish(OrgGraph::Events::UpcomingLeavingDateRecorded, effective_on: "2026-03-01", left_on: "2026-03-31")

  def upcoming_leaving = as_tenant { OrgGraph::Repository.new.load_person(@ada.id).upcoming_leaving }

  def upcoming_events = as_tenant { Rails.configuration.event_store.read.of_type(UPCOMING_EVENTS).to_a }

  should "hold the date a stream records, with the day it arrived and its provider" do
    hold

    assert_equal({ left_on: Date.new(2026, 3, 31), provider: "espalia", upcoming_since: Date.new(2026, 3, 1) }, upcoming_leaving)
  end

  should "hold nothing once the date is dropped" do
    hold
    publish(OrgGraph::Events::UpcomingLeavingDateDropped, effective_on: "2026-03-02", left_on: "2026-03-31", reason: "superseded")

    assert_nil upcoming_leaving
  end

  should "hold nothing once the leaving moves" do
    hold
    as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-03-02", employment_status: "left", left_on: "2026-03-02") }

    assert_nil upcoming_leaving
  end

  should "hold nothing once they come back" do
    hold
    as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-03-02", employment_status: "employed") }

    assert_nil upcoming_leaving
  end

  should "hold nothing once they are forgotten" do
    hold
    as_tenant { @handler.forget_person(@ada.id, effective_on: "2026-03-02", reason: "retention") }

    assert_nil upcoming_leaving
  end

  should "write neither event from any sync in this release, even one sending a later leaving date" do
    grace = as_tenant { create(:person, tenant: @tenant) }
    as_tenant do
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-03-02", employment_status: "left", left_on: "2026-04-30")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-03-03", employment_status: "left")
      @handler.sync_person(grace.id, **ESPALIA, effective_on: "2026-03-02", employment_status: "left", started_on: "2025-01-01", left_on: "2026-04-30")
      @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-03-04", employment_status: "employed")
      @handler.forget_person(grace.id, effective_on: "2026-03-05", reason: "retention")
    end

    assert_empty upcoming_events
  end

  should "build neither event anywhere in the app but its own class" do
    builders = Rails.root.glob("app/**/*.rb").select { |path| path.read.match?(/UpcomingLeavingDate(Recorded|Dropped)\.new/) }

    assert_empty builders
  end
end
