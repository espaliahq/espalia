# frozen_string_literal: true

require "test_helper"

class OrgGraph::DropDisconnectedUpcomingLeavingsJobTest < ActiveJob::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2025-01-01")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def leaver(provider: "hibob", syncing_as: -> { @tenant.reload.hris_connection })
    as_tenant do
      hris = provider == "hibob" ? { hris_source: "hibob", external_id: SecureRandom.hex(4) } : {}
      create(:person, tenant: @tenant, **hris).tap do |person|
        @handler.sync_person(person.id, provider:, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        @handler.sync_person(person.id, provider:, effective_on: "2026-03-01", employment_status: "left", left_on: "2026-03-31", syncing_as:)
      end
    end
  end

  def upcoming = as_tenant { OrgUpcomingLeaving.pluck(:person_id) }

  def drops(person)
    as_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id))
           .of_type(OrgGraph::Events::UpcomingLeavingDateDropped).map { it.data[:reason] }
    end
  end

  def left_on(person) = as_tenant { OrgGraph::Repository.new.load_person(person.id).left_on }

  should "drop the HRIS's upcoming dates once it is disconnected, and leave the leaving where it is" do
    sam = leaver

    perform_enqueued_jobs { travel_to(Time.utc(2026, 3, 2, 12)) { Tenant.find(@tenant.id).disconnect_hris! } }

    assert_empty upcoming
    assert_equal [ "disconnected" ], drops(sam)
    assert_equal Date.new(2026, 3, 1), left_on(sam)
  end

  should "drop them once another account is saved" do
    sam = leaver

    perform_enqueued_jobs { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") }

    assert_empty upcoming
    assert_equal [ "disconnected" ], drops(sam)
  end

  should "drop nothing when a new API token is saved for the same service user" do
    sam = leaver

    perform_enqueued_jobs { Tenant.find(@tenant.id).update_hris!(api_token: "tok-rotated") }
    perform_enqueued_jobs { OrgGraph::DropDisconnectedUpcomingLeavingsJob.perform_later(@tenant.reload, "hibob") }

    assert_equal [ sam.id ], upcoming
    assert_empty drops(sam)
  end

  should "keep the dates when the same service user reconnects before the drop runs, and drop them when it runs first" do
    kept = leaver
    secrets = @tenant.reload.hris_secrets
    reconnect = -> { Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: true }, service_user_id: secrets.service_user_id, api_token: "tok-fresh") }

    Tenant.find(@tenant.id).disconnect_hris!
    reconnect.()
    perform_enqueued_jobs

    assert_equal [ kept.id ], upcoming
    assert_empty drops(kept)

    perform_enqueued_jobs { Tenant.find(@tenant.id).disconnect_hris! }
    reconnect.()

    assert_empty upcoming
    assert_equal [ "disconnected" ], drops(kept)
  end

  should "drop a date that carries no account" do
    sam = leaver(syncing_as: nil)

    perform_enqueued_jobs { Tenant.find(@tenant.id).disconnect_hris! }

    assert_equal [ "disconnected" ], drops(sam)
  end

  should "keep a date the new account sent before the job ran, and drop nothing more when it runs again" do
    old = leaver
    Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
    fresh = leaver

    2.times { perform_enqueued_jobs { OrgGraph::DropDisconnectedUpcomingLeavingsJob.perform_later(@tenant.reload, "hibob") } }

    assert_equal [ fresh.id ], upcoming
    assert_equal [ "disconnected" ], drops(old)
    assert_empty drops(fresh)
  end

  should "keep a date recorded with no account once the new account sends it again before the drop runs" do
    sam = leaver(syncing_as: nil)
    Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
    as_tenant do
      @handler.sync_person(sam.id, provider: "hibob", effective_on: "2026-03-02", employment_status: "left", left_on: "2026-03-31",
                                   syncing_as: -> { @tenant.reload.hris_connection })
    end

    perform_enqueued_jobs

    assert_equal [ sam.id ], upcoming
    assert_empty drops(sam)
    assert_equal [ Date.new(2026, 3, 1) ], as_tenant { OrgUpcomingLeaving.pluck(:upcoming_since) }
  end

  should "report a person whose drop fails and still drop the rest" do
    sam, ana = leaver, leaver
    failing = [ sam.id, ana.id ].min
    build = OrgGraph::CommandHandler.method(:new)
    flaky = lambda do |**options|
      build.call(**options).tap do |real|
        real.define_singleton_method(:drop_disconnected_upcoming_leaving) do |person_id, **options|
          raise ActiveRecord::Deadlocked, "deadlock" if person_id == failing

          super(person_id, **options)
        end
      end
    end
    reported = []

    Rails.error.stub(:report, ->(error, **) { reported << error.class }) do
      OrgGraph::CommandHandler.stub(:new, flaky) { perform_enqueued_jobs { Tenant.find(@tenant.id).disconnect_hris! } }
    end

    assert_equal [ ActiveRecord::Deadlocked ], reported
    assert_equal [ failing ], upcoming
  end

  should "judge each date against the account saved when it reaches that person, not when the job began" do
    began = Tenant.find(@tenant.id)
    Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
    fresh = leaver

    as_tenant { OrgGraph::DropDisconnectedUpcomingLeavingsJob.new.perform(began, "hibob") }

    assert_equal [ fresh.id ], upcoming
  end

  should "keep another provider's upcoming dates" do
    ana = leaver(provider: "espalia", syncing_as: nil)

    perform_enqueued_jobs { Tenant.find(@tenant.id).disconnect_hris! }

    assert_equal [ ana.id ], upcoming
  end

  should "queue nothing when only the sync is turned off" do
    leaver

    assert_no_enqueued_jobs(only: OrgGraph::DropDisconnectedUpcomingLeavingsJob) do
      Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false })
    end
  end

  should "report a drop the queue refuses, and still save the disconnect" do
    reported = []
    refuse = ->(*) { raise ActiveJob::EnqueueError, "queue down" }

    Rails.error.stub(:report, ->(error, **) { reported << error.class }) do
      OrgGraph::DropDisconnectedUpcomingLeavingsJob.stub(:perform_later, refuse) { Tenant.find(@tenant.id).disconnect_hris! }
    end

    assert_equal [ ActiveJob::EnqueueError ], reported
    assert_not Tenant.find(@tenant.id).hris_config.sync_enabled
  end

  should "queue the drop only once the save commits" do
    leaver

    assert_no_enqueued_jobs(only: OrgGraph::DropDisconnectedUpcomingLeavingsJob) do
      Tenant.transaction do
        Tenant.find(@tenant.id).disconnect_hris!
        raise ActiveRecord::Rollback
      end
    end
  end
end
