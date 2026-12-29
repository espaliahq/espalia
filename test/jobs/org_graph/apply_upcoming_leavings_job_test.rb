# frozen_string_literal: true

require "test_helper"
require "fugit"
require_relative "../../support/rebuild_lock"

class OrgGraph::ApplyUpcomingLeavingsJobTest < ActiveSupport::TestCase
  include RebuildLock

  ESPALIA = { provider: "espalia" }.freeze
  DUE = Time.utc(2026, 3, 31, 12)

  def handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  def tenant_holding(left_on: "2026-03-31", sent_by: nil, **tenant)
    tenant = create(:tenant, :with_hibob_config, **tenant)
    person = ActsAsTenant.with_tenant(tenant) do
      create(:person, tenant:).tap do |person|
        handler.record_person(person.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        syncing_as = (-> { sent_by.(tenant) } if sent_by)
        handler.sync_person(person.id, **ESPALIA, effective_on: "2026-03-01", employment_status: "left", left_on:, syncing_as:)
      end
    end
    [ tenant, person ]
  end

  def left_on(tenant, person) = ActsAsTenant.with_tenant(tenant) { OrgGraph::Repository.new.load_person(person.id).left_on }

  def synced(tenant, at:, upcoming: at)
    tenant.update!(hris_config: tenant.hris_config.tap do
      it.last_synced_at = at
      it.upcoming_leavings_synced_at = upcoming
    end)
  end

  should "write each date due, and leave the rest upcoming" do
    tenant, due = tenant_holding
    later = ActsAsTenant.with_tenant(tenant) do
      create(:person, tenant:).tap do |person|
        handler.record_person(person.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        handler.sync_person(person.id, **ESPALIA, effective_on: "2026-03-01", employment_status: "left", left_on: "2026-04-30")
      end
    end

    result = travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

    assert_equal({ tenant.id => { applied: 1, refused: 0, disconnected: 0, failed: 0 } }, result)
    assert_equal Date.new(2026, 3, 31), left_on(tenant, due)
    assert_equal Date.new(2026, 3, 1), left_on(tenant, later)
    assert_equal [ later.id ], ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.pluck(:person_id) }
  end

  should "keep a tenant's dates upcoming while its sync is off, and write them on the first run once it is on" do
    tenant, person = tenant_holding
    tenant.update!(hris_config: tenant.hris_config.tap { it.sync_enabled = false })

    travel_to(DUE) { assert_equal({ tenant.id => :skipped_while_sync_off }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now) }
    assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
    assert_equal [ person.id ], ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.pluck(:person_id) }

    tenant.update!(hris_config: tenant.hris_config.tap { it.sync_enabled = true })
    travel_to(DUE + 1.day) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

    assert_equal Date.new(2026, 3, 31), left_on(tenant, person)
  end

  should "write nothing for a person reached after the sync is turned off mid-run" do
    tenant, first = tenant_holding
    second = ActsAsTenant.with_tenant(tenant) do
      create(:person, tenant:).tap do |person|
        handler.record_person(person.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        handler.sync_person(person.id, **ESPALIA, effective_on: "2026-03-01", employment_status: "left", left_on: "2026-03-31")
      end
    end
    build = OrgGraph::CommandHandler.method(:new)
    switching = lambda do |**options|
      build.call(**options).tap do |real|
        real.define_singleton_method(:apply_upcoming_leaving) do |person_id, **options|
          super(person_id, **options).tap { tenant.update!(hris_config: tenant.hris_config.tap { it.sync_enabled = false }) }
        end
      end
    end

    result = OrgGraph::CommandHandler.stub(:new, switching) { travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now } }

    assert_equal({ applied: 1, refused: 0, disconnected: 0, failed: 0 }, result[tenant.id])
    written, waiting = [ first, second ].partition { left_on(tenant, it) == Date.new(2026, 3, 31) }
    assert_equal 1, written.size
    assert_equal Date.new(2026, 3, 1), left_on(tenant, waiting.first)
    assert_equal [ waiting.first.id ], ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.pluck(:person_id) }
  end

  should "write nothing for a tenant with no HRIS connected" do
    tenant, person = tenant_holding
    tenant.update!(hris_credentials: {})

    travel_to(DUE) { assert_equal({ tenant.id => :skipped_while_sync_off }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now) }
    assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
  end

  should "still drop and report, while the sync is off, a due date whose provider no longer supplies the person's status" do
    tenant = create(:tenant, :with_hibob_config)
    person = ActsAsTenant.with_tenant(tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2025-01-01")
      create(:person, tenant:, hris_source: "hibob", external_id: "hb-1").tap do |person|
        handler.sync_person(person.id, provider: "hibob", effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        handler.sync_person(person.id, provider: "hibob", employment_status: "left", effective_on: "2026-03-01", left_on: "2026-03-31")
      end
    end
    person.update_columns(external_id: nil)
    tenant.update!(hris_config: tenant.hris_config.tap { it.sync_enabled = false })
    reported = []

    result = Rails.error.stub(:report, ->(error, **) { reported << error.class }) do
      travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }
    end

    assert_equal({ tenant.id => :skipped_while_sync_off }, result)
    assert_equal [ OrgGraph::ApplyUpcomingLeavingsJob::Refused ], reported
    assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
    assert_empty ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.all }
  end

  should "write a date the tenant's current HRIS account sent" do
    tenant, person = tenant_holding(sent_by: :hris_connection.to_proc)

    result = travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

    assert_equal 1, result[tenant.id][:applied]
    assert_equal Date.new(2026, 3, 31), left_on(tenant, person)
  end

  should "write a date sent before a new API token was saved for the same service user" do
    tenant, person = tenant_holding(sent_by: :hris_connection.to_proc)
    tenant.update_hris!(api_token: "tok-rotated")

    result = travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

    assert_equal 1, result[tenant.id][:applied]
    assert_equal Date.new(2026, 3, 31), left_on(tenant, person)
  end

  should "write a date stamped with the digest a release before this one stored for the current account" do
    legacy = ->(tenant) { Tenant::HrisConnection.new(digest: tenant.hris_connection.legacy_digest, legacy_digest: nil) }
    tenant, person = tenant_holding(sent_by: legacy)

    result = travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

    assert_equal 1, result[tenant.id][:applied]
    assert_equal Date.new(2026, 3, 31), left_on(tenant, person)
  end

  should "drop as disconnected, not write, a date another HRIS account sent" do
    tenant, person = tenant_holding(sent_by: :hris_connection.to_proc)
    tenant.update!(hris_credentials: tenant.hris_credentials.merge("service_user_id" => "another-service-user"))

    result = travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

    assert_equal({ applied: 0, refused: 0, disconnected: 1, failed: 0 }, result[tenant.id])
    assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
    dropped = ActsAsTenant.with_tenant(tenant) do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).of_type(OrgGraph::Events::UpcomingLeavingDateDropped).to_a
    end
    assert_equal [ "disconnected" ], dropped.map { it.data[:reason] }
    assert_empty ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.all }
  end

  should "write each tenant's dates on that tenant's own day" do
    behind, waiting = tenant_holding(time_zone: "America/Los_Angeles")
    ahead, due = tenant_holding(time_zone: "Pacific/Auckland")

    travel_to(Time.utc(2026, 3, 30, 12)) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

    assert_equal Date.new(2026, 3, 1), left_on(behind, waiting)
    assert_equal Date.new(2026, 3, 31), left_on(ahead, due)
  end

  should "drop and report a date whose provider no longer supplies the person's status" do
    tenant = create(:tenant, :with_hibob_config)
    person = ActsAsTenant.with_tenant(tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2025-01-01")
      create(:person, tenant:, hris_source: "hibob", external_id: "hb-1").tap do |person|
        hibob = { provider: "hibob", employment_status: "left" }
        handler.sync_person(person.id, provider: "hibob", effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
        handler.sync_person(person.id, **hibob, effective_on: "2026-03-01", left_on: "2026-03-31")
      end
    end
    person.update_columns(external_id: nil)
    reported = []

    result = Rails.error.stub(:report, ->(error, **) { reported << error.class }) do
      travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }
    end

    assert_equal({ applied: 0, refused: 1, disconnected: 0, failed: 0 }, result[tenant.id])
    assert_equal [ OrgGraph::ApplyUpcomingLeavingsJob::Refused ], reported
    assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
    assert_empty ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.all }
  end

  should "report a person who fails, keep their date upcoming and go on with the others" do
    failing, stuck = tenant_holding
    other, due = tenant_holding
    build = OrgGraph::CommandHandler.method(:new)
    flaky = lambda do |**options|
      build.call(**options).tap do |real|
        real.define_singleton_method(:apply_upcoming_leaving) do |person_id, **options|
          raise ActiveRecord::Deadlocked, "deadlock" if person_id == stuck.id

          super(person_id, **options)
        end
      end
    end
    reported = []

    result = Rails.error.stub(:report, ->(error, **) { reported << error.class }) do
      OrgGraph::CommandHandler.stub(:new, flaky) { travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now } }
    end

    assert_equal({ applied: 0, refused: 0, disconnected: 0, failed: 1 }, result[failing.id])
    assert_equal({ applied: 1, refused: 0, disconnected: 0, failed: 0 }, result[other.id])
    assert_equal [ ActiveRecord::Deadlocked ], reported
    assert_equal Date.new(2026, 3, 1), left_on(failing, stuck)
    assert_equal Date.new(2026, 3, 31), left_on(other, due)
  end

  should "skip a tenant while its structure rebuilds, and write its dates on the next run" do
    tenant, person = tenant_holding

    travel_to(DUE) do
      while_rebuilding(tenant, OrgGraph::Projections::Structure) do
        assert_equal({ tenant.id => :skipped_while_rebuilding }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now)
      end
      assert_equal Date.new(2026, 3, 1), left_on(tenant, person)

      assert_equal({ tenant.id => { applied: 1, refused: 0, disconnected: 0, failed: 0 } }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now)
    end
    assert_equal Date.new(2026, 3, 31), left_on(tenant, person)
  end

  should "skip a tenant while a projection the leaving writes rebuilds, reporting nothing" do
    tenant, person = tenant_holding
    reported = []

    travel_to(DUE) do
      Rails.error.stub(:report, ->(error, **) { reported << error }) do
        while_rebuilding(tenant, OrgGraph::Projections::History) do
          assert_equal({ tenant.id => :skipped_while_rebuilding }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now)
        end
      end
    end
    assert_empty reported
    assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
  end

  should "stamp the leaving it writes as the system's, under the job's id" do
    tenant, person = tenant_holding
    job = OrgGraph::ApplyUpcomingLeavingsJob.new

    travel_to(DUE) { job.perform_now }
    left = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant:))
                .of_type(OrgGraph::Events::PersonLeft).to_a.last

    assert_equal "system", left.metadata[:acting_via].to_s
    assert_equal job.job_id, left.metadata[:correlation_id]
  end

  should "write each person under the cut-over's lock" do
    tenant, = tenant_holding
    held = []
    hold_off = OrgGraph::PeopleCutover.method(:hold_off)

    OrgGraph::PeopleCutover.stub(:hold_off, ->(t, &block) { held << t.id; hold_off.call(t, &block) }) do
      travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }
    end
    assert_equal [ tenant.id ], held
  end

  should "write nothing while the upcoming dates rebuild, and write them on the next run" do
    tenant, person = tenant_holding

    travel_to(DUE) do
      while_rebuilding(tenant, OrgGraph::Projections::UpcomingLeavings) do
        assert_empty OrgGraph::ApplyUpcomingLeavingsJob.perform_now
        assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
      end
      replay(tenant, OrgGraph::Projections::UpcomingLeavings)

      assert_equal({ tenant.id => { applied: 1, refused: 0, disconnected: 0, failed: 0 } }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now)
    end
  end

  should "run every hour in production, so each tenant's day is met within the hour" do
    entry = YAML.load_file(Rails.root.join("config/recurring.yml")).dig("production", "org_graph_apply_upcoming_leavings")

    assert_equal "OrgGraph::ApplyUpcomingLeavingsJob", entry["class"]
    assert_equal "47 * * * *", Fugit.parse(entry["schedule"]).to_cron_s
  end

  should "skip a tenant while its people cut-over runs" do
    tenant, person = tenant_holding
    cutover = PG.connect(ActiveRecord::Base.connection.raw_connection.conninfo_hash.slice(:host, :port, :user, :password, :dbname).compact)
    cutover.exec_params("SELECT pg_advisory_lock($1)", [ OrgGraph::PeopleCutover.lock_key(tenant) ])

    travel_to(DUE) { assert_equal({ tenant.id => :skipped_during_cutover }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now) }
    assert_equal Date.new(2026, 3, 1), left_on(tenant, person)
  ensure
    cutover&.close
  end

  context "after a sync on a release that records no upcoming dates" do
    should "write nothing for that tenant until a sync on this release has run" do
      tenant, person = tenant_holding
      synced(tenant, at: DUE - 2.hours)
      synced(tenant, at: DUE - 1.hour, upcoming: DUE - 2.hours)
      events = -> { ActsAsTenant.with_tenant(tenant) { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).count } }
      before = events.call

      travel_to(DUE) { assert_equal({ tenant.id => :skipped_until_current_sync }, OrgGraph::ApplyUpcomingLeavingsJob.perform_now) }
      assert_equal before, events.call
      assert_equal [ person.id ], ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.pluck(:person_id) }

      synced(tenant, at: DUE + 30.minutes)
      travel_to(DUE + 1.hour) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }
      assert_equal Date.new(2026, 3, 31), left_on(tenant, person)
    end

    should "skip a tenant that synced before upcoming dates were stamped at all, and go on with the others" do
      stale, waiting = tenant_holding
      synced(stale, at: DUE - 1.hour, upcoming: nil)
      current, written = tenant_holding
      synced(current, at: DUE - 1.hour)

      result = travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

      assert_equal :skipped_until_current_sync, result[stale.id]
      assert_equal({ applied: 1, refused: 0, disconnected: 0, failed: 0 }, result[current.id])
      assert_equal Date.new(2026, 3, 1), left_on(stale, waiting)
      assert_equal Date.new(2026, 3, 31), left_on(current, written)
    end

    should "write for a tenant whose stamp stands with no last sync, rather than wait forever" do
      tenant, person = tenant_holding
      synced(tenant, at: nil, upcoming: DUE - 1.hour)

      travel_to(DUE) { OrgGraph::ApplyUpcomingLeavingsJob.perform_now }

      assert_equal Date.new(2026, 3, 31), left_on(tenant, person)
    end
  end
end
