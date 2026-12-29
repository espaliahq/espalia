# frozen_string_literal: true

require "test_helper"

class OrgGraph::RestampUpcomingLeavingsJobTest < ActiveJob::TestCase
  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2025-01-01")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def stamped_before_this_release = Tenant::HrisConnection.new(digest: @tenant.reload.hris_connection.legacy_digest, legacy_digest: nil)

  def leaver(syncing_as: -> { stamped_before_this_release })
    as_tenant do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: SecureRandom.hex(4)).tap do |person|
        @handler.sync_person(person.id, provider: "hibob", effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        @handler.sync_person(person.id, provider: "hibob", effective_on: "2026-03-01", employment_status: "left", left_on: "2026-03-31", syncing_as:)
      end
    end
  end

  def upcoming(person) = as_tenant { OrgGraph::Repository.new.load_person(person.id).upcoming_leaving }

  def recorded(person)
    as_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id))
           .of_type(OrgGraph::Events::UpcomingLeavingDateRecorded).to_a
    end
  end

  def apply_on_its_day(person)
    tenant = Tenant.find(@tenant.id)
    as_tenant { @handler.apply_upcoming_leaving(person.id, today: Date.new(2026, 3, 31), connected_as: -> { tenant.saved_hris_sync }) }
  end

  should "stamp a date carrying the digest before a new API token with the digest after it, keeping the day it arrived" do
    sam = leaver
    before = stamped_before_this_release.digest

    perform_enqueued_jobs { travel_to(Time.utc(2026, 3, 10, 12)) { Tenant.find(@tenant.id).update_hris!(api_token: "tok-rotated") } }

    assert_equal [ before, @tenant.reload.hris_connection.digest ], recorded(sam).map { it.data[:connection_digest] }
    assert_equal Date.new(2026, 3, 1), upcoming(sam)[:upcoming_since]
    assert_equal :applied, apply_on_its_day(sam)
  end

  should "write a date stamped before a new API token when its day comes before the restamp runs" do
    sam = leaver

    2.times { |n| Tenant.find(@tenant.id).update_hris!(api_token: "tok-rotated-#{n}") }

    assert_equal :applied, apply_on_its_day(sam)
  end

  should "keep the day a date arrived when a sync sends it after a new API token and before the restamp runs" do
    sam = leaver
    Tenant.find(@tenant.id).update_hris!(api_token: "tok-rotated")

    as_tenant do
      @handler.sync_person(sam.id, provider: "hibob", effective_on: "2026-03-10", employment_status: "left", left_on: "2026-03-31",
                                   syncing_as: -> { @tenant.reload.hris_connection })
    end

    assert_equal @tenant.reload.hris_connection.digest, recorded(sam).last.data[:connection_digest]
    assert_equal Date.new(2026, 3, 1), upcoming(sam)[:upcoming_since]
  end

  should "stamp nothing once another service user is saved before it runs" do
    sam = leaver
    from = @tenant.reload.hris_connection.legacy_digest
    to = Tenant.find(@tenant.id).tap { it.update_hris!(api_token: "tok-rotated") }.hris_connection.digest
    Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")

    perform_enqueued_jobs(only: OrgGraph::RestampUpcomingLeavingsJob) { OrgGraph::RestampUpcomingLeavingsJob.perform_later(@tenant.reload, "hibob", from, to) }

    assert_equal 1, recorded(sam).size
  end

  should "leave a date the account's digest now already carries" do
    sam = leaver(syncing_as: -> { @tenant.reload.hris_connection })

    perform_enqueued_jobs { Tenant.find(@tenant.id).update_hris!(api_token: "tok-rotated") }

    assert_equal 1, recorded(sam).size
    assert_equal :applied, apply_on_its_day(sam)
  end

  should "queue nothing when the save keeps the token" do
    leaver

    assert_no_enqueued_jobs(only: OrgGraph::RestampUpcomingLeavingsJob) { Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: true }) }
  end
end
