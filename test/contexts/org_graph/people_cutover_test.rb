# frozen_string_literal: true

require "test_helper"
require_relative "../../support/advisory_lock_spy"
require_relative "../../support/no_side_effects"

class OrgGraph::PeopleCutoverTest < ActiveSupport::TestCase
  include AdvisoryLockSpy
  include NoSideEffects

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .claim_facts(OrgGraph::StructureAggregate::HRIS_FACTS, "hibob", effective_on: "2026-11-01")
      @lead = create(:person, tenant: @tenant, job_title: "Lead", external_id: "bob-1", hris_source: "hibob")
      @synced = create(:person, tenant: @tenant, job_title: "Engineer", manager: @lead, external_id: "bob-2", hris_source: "hibob")
      @by_hand = create(:person, tenant: @tenant, job_title: "Contractor", status: "inactive")
      [ @lead, @synced ].each do |person|
        @handler.record_person(person.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed",
                                          title: person.job_title, manager_id: person.manager_id)
      end
    end
    @cutover = OrgGraph::PeopleCutover.new(@tenant)
  end

  context "a dry run" do
    should "report who it would record and keep nothing" do
      report = @cutover.run(apply: false)

      assert_equal [ @by_hand.id ], report.recorded
      assert_empty report.differences
      assert_not report.applied
      assert_not @tenant.reload.org_graph_people_projected?
      assert_empty stream(@by_hand)
    end
  end

  should "try its key, then hold the structure's lock, then the tenant's row, and no other lock however many people it folds" do
    as_tenant do
      [ @by_hand, *create_list(:person, 25, tenant: @tenant) ].each do |person|
        @handler.record_person(person.id, **OrgGraph::PeopleCutover.row_facts(person))
      end
    end

    report = nil
    taken = locks_taken { report = @cutover.run(apply: true) }

    assert report.applied
    assert_empty report.recorded
    assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ], [ structure_stream, false ],
                   [ :tenant_row, "NO KEY UPDATE" ], [ :tenant_row, "WRITE" ] ], taken
  end

  should "record an HRIS person as their HRIS's while a Structure rebuild has emptied the fact providers" do
    unrecorded = as_tenant { create(:person, tenant: @tenant, job_title: "Analyst", external_id: "bob-3", hris_source: "hibob") }
    OrgGraph::Projections::Structure.reset!(tenant: @tenant)

    report = @cutover.run(apply: true)

    assert report.applied
    assert_equal "hibob", stream(unrecorded).sole.data[:provider]
    assert_equal "espalia", stream(@by_hand).sole.data[:provider]
  end

  context "a clean cut-over" do
    setup { @report = @cutover.run(apply: true) }

    should "hand the columns to the streams, leaving every row as it was" do
      assert @report.applied
      assert @tenant.reload.org_graph_people_projected?
      as_tenant do
        assert_equal [ "Engineer", @lead.id, "active" ], @synced.reload.slice(:job_title, :manager_id, :status).values
        assert_equal [ "Contractor", nil, "inactive" ], @by_hand.reload.slice(:job_title, :manager_id, :status).values
      end
    end

    should "record someone with no HRIS id as Espalia's, from their row" do
      recorded = stream(@by_hand).sole

      assert_kind_of OrgGraph::Events::PersonRecorded, recorded
      assert_equal [ "espalia", "left", "Contractor" ], recorded.data.values_at(:provider, :employment_status, :title)
      assert_equal "system", recorded.metadata[:acting_via]
    end

    should "refuse a second cut-over" do
      assert_raises(OrgGraph::PeopleCutover::AlreadyCutOver) { @cutover.run(apply: true) }
    end
  end

  should "record a person who carries an HRIS id as that provider's" do
    as_tenant { @by_hand.update!(external_id: "bob-3", hris_source: "hibob") }

    @cutover.run(apply: true)

    assert_equal "hibob", stream(@by_hand).sole.data[:provider]
  end

  should "record a person whose HRIS does not hold their facts as Espalia's" do
    as_tenant do
      @by_hand.update!(external_id: "bob-3", hris_source: "hibob")
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      OrgGraph::PeopleCutover::RECORDED_FACTS.each { structure.set_fact_provider(it, "espalia", effective_on: "2026-11-01") }
    end

    assert @cutover.run(apply: true).applied

    assert_equal "espalia", stream(@by_hand).sole.data[:provider]
  end

  context "a row the stream disagrees with" do
    setup { as_tenant { @synced.update_columns(job_title: "Staff engineer") } }

    should "name the person and column and keep nothing" do
      report = @cutover.run(apply: true)

      assert_equal({ "job_title" => [ @synced.id ] }, report.differences)
      assert_not report.applied
      assert_not @tenant.reload.org_graph_people_projected?
      as_tenant { assert_equal "Staff engineer", @synced.reload.job_title }
    end

    should "take the stream's value when the operator accepts it" do
      assert @cutover.run(apply: true, accept_stream: true).applied

      as_tenant { assert_equal "Engineer", @synced.reload.job_title }
    end
  end

  should "record a person who manages themself with no manager, and report the difference" do
    as_tenant { @by_hand.update_columns(manager_id: @by_hand.id) }

    report = @cutover.run(apply: true)

    assert_equal({ "manager_id" => [ @by_hand.id ] }, report.differences)
    assert_empty report.failed
  end

  should "keep nothing when someone cannot be recorded" do
    failing = Object.new
    def failing.record_person(*, **) = raise("recording failed")

    report = OrgGraph::CommandHandler.stub(:new, failing) { @cutover.run(apply: true) }

    assert_equal({ @by_hand.id => "RuntimeError" }, report.failed)
    assert_not report.applied
    assert_not @tenant.reload.org_graph_people_projected?
  end

  context "looking up one person in a console" do
    should "hand back the error that stopped them, message and all, and keep nothing" do
      failing = Object.new
      def failing.record_person(*, **) = raise("recording failed")

      failure = OrgGraph::CommandHandler.stub(:new, failing) { assert_no_side_effects { @cutover.failure_for(@by_hand.id) } }

      assert_instance_of RuntimeError, failure
      assert_equal "recording failed", failure.message
      assert_empty stream(@by_hand)
    end

    should "record someone who would record cleanly, then roll them back" do
      events = Rails.configuration.event_store.read.count

      assert_nil assert_no_side_effects { @cutover.failure_for(@by_hand.id) }

      assert_empty stream(@by_hand)
      assert_equal events, Rails.configuration.event_store.read.count
      assert_not @tenant.reload.org_graph_people_projected?
    end

    should "hand back the error for an id no person has, rather than raise it" do
      failure = assert_no_side_effects { @cutover.failure_for(SecureRandom.uuid_v7) }

      assert_instance_of ActiveRecord::RecordNotFound, failure
    end

    should "say a tenant is already cut over" do
      @cutover.run(apply: true)

      assert_raises(OrgGraph::PeopleCutover::AlreadyCutOver) { @cutover.failure_for(@by_hand.id) }
    end

    should "refuse while a sync runs, before it waits for the structure's lock" do
      syncing = held_off_on_another_connection

      taken = locks_taken do
        assert_raises(OrgGraph::PeopleCutover::SyncRunning) { @cutover.failure_for(@by_hand.id) }
      end

      assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ] ], taken
    ensure
      release(syncing) if syncing
    end

    should "take the sync lock and then the structure's, as a cut-over does" do
      taken = locks_taken { @cutover.failure_for(@by_hand.id) }

      assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ], [ structure_stream, false ] ], taken.first(2)
    end
  end

  should "report a database error on one person and still finish the run" do
    as_tenant { @second_by_hand = create(:person, tenant: @tenant) }
    failing_id = [ @by_hand.id, @second_by_hand.id ].min
    real = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    flaky = Object.new
    flaky.define_singleton_method(:record_person) do |id, **facts|
      ActiveRecord::Base.connection.execute("SELECT 1/0") if id == failing_id
      real.record_person(id, **facts)
    end

    report = OrgGraph::CommandHandler.stub(:new, flaky) { @cutover.run(apply: false) }

    assert_equal [ failing_id ], report.failed.keys
    assert_equal "ActiveRecord::StatementInvalid", report.failed[failing_id]
    assert_equal [ ([ @by_hand.id, @second_by_hand.id ] - [ failing_id ]).sole ], report.recorded
  end

  should "record the next person after a database error reading one person's facts, and name that error to the console" do
    as_tenant { @second_by_hand = create(:person, tenant: @tenant) }
    failing_id, other_id = [ @by_hand.id, @second_by_hand.id ].sort
    original = OrgGraph::PeopleCutover.method(:row_facts)
    flaky = lambda do |person, **options|
      ActiveRecord::Base.connection.execute("SELECT 1/0") if person.id == failing_id
      original.call(person, **options)
    end

    report, failure = OrgGraph::PeopleCutover.stub(:row_facts, flaky) do
      [ @cutover.run(apply: false), @cutover.failure_for(failing_id) ]
    end

    assert_equal({ failing_id => "ActiveRecord::StatementInvalid" }, report.failed)
    assert_equal [ other_id ], report.recorded
    assert_instance_of ActiveRecord::StatementInvalid, failure
    assert_match(/division by zero/, failure.message)
  end

  should "wait for a running sync, then cut over once it ends" do
    syncing = held_off_on_another_connection

    error = assert_raises(OrgGraph::PeopleCutover::SyncRunning) { @cutover.run(apply: true) }
    assert_match(/sync is running/, error.message)

    release(syncing)
    assert @cutover.run(apply: true).applied
  end

  should "refuse while a sync runs before it waits for the structure's lock or the tenant's row" do
    syncing = held_off_on_another_connection

    taken = locks_taken do
      assert_raises(OrgGraph::PeopleCutover::SyncRunning) { @cutover.run(apply: true) }
    end

    assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ] ], taken
  ensure
    release(syncing) if syncing
  end

  should "say a tenant is already cut over, rather than that a sync is running" do
    @cutover.run(apply: true)
    @cutover.define_singleton_method(:exclusive_lock) { false }

    assert_raises(OrgGraph::PeopleCutover::AlreadyCutOver) { @cutover.run(apply: true) }
  end

  context "a leaver recorded from their row" do
    setup do
      as_tenant do
        @by_hand.update!(external_id: "bob-3", hris_source: "hibob",
                         hris_raw_data: { "id" => "bob-3", "internal" => { "terminationDate" => "2019-03-15" } })
      end
    end

    should "leave on the termination date their stored HRIS record holds" do
      report = @cutover.run(apply: true)

      recorded = stream(@by_hand).sole
      assert_equal [ "left", "2019-03-15", "hris_termination_date" ],
                   recorded.data.values_at(:employment_status, :left_on, :left_on_source)
      assert_equal({ "hris_termination_date" => 1 }, report.left_on_sources)
      as_tenant { assert_equal Date.new(2019, 3, 15), OrgLeaver.find_by(person_id: @by_hand.id).left_on }
    end

    should "fall due for forgetting one retention period after the termination date" do
      @cutover.run(apply: true)
      forgetting = OrgGraph::Forgetting.new(@tenant.reload, hris: nil)

      assert_empty forgetting.dry_run(on: Date.new(2026, 3, 14)).person_ids
      assert_equal [ @by_hand.id ], forgetting.dry_run(on: Date.new(2026, 3, 15)).person_ids
    end

    should "leave on the row's last update when the record holds no termination date" do
      as_tenant { @by_hand.update_columns(hris_raw_data: { "id" => "bob-3" }, updated_at: Time.zone.parse("2025-06-30 10:00")) }

      report = @cutover.run(apply: true)

      assert_equal [ "2025-06-30", "row_updated" ], stream(@by_hand).sole.data.values_at(:left_on, :left_on_source)
      assert_equal({ "row_updated" => 1 }, report.left_on_sources)
    end

    should "date the leaving by the row and hold a termination date after the cut-over as upcoming" do
      terminates = (@tenant.today + 30).iso8601
      @tenant.update!(hris_config: HrisConfig.new(provider: "hibob", sync_enabled: true),
                      hris_credentials: { "service_user_id" => "test-service-user", "api_token" => "test-api-token" })
      as_tenant { @by_hand.update_columns(hris_raw_data: { "internal" => { "terminationDate" => terminates } }, updated_at: Time.zone.parse("2025-06-30 10:00")) }

      @cutover.run(apply: true)

      recorded, held = stream(@by_hand)
      assert_equal [ "2025-06-30", "row_updated" ], recorded.data.values_at(:left_on, :left_on_source)
      assert_equal [ OrgGraph::Events::UpcomingLeavingDateRecorded, terminates ], [ held.class, held.data[:left_on].to_s ]
    end

    should "count leavers by source, best evidence first" do
      as_tenant do
        create(:person, tenant: @tenant, status: "inactive", hris_raw_data: nil)
        create(:person, tenant: @tenant, status: "inactive", hris_raw_data: nil).update_columns(updated_at: Time.zone.parse("2025-06-30 10:00"))
      end

      report = @cutover.run(apply: false)

      assert_equal [ [ "hris_termination_date", 1 ], [ "row_updated", 1 ], [ "first_recorded", 1 ] ], report.left_on_sources.to_a
    end

    should "take no leaving date from the last update of a row still active" do
      as_tenant { @by_hand.update_columns(status: "active", hris_raw_data: nil, updated_at: Time.zone.parse("2025-06-30 10:00")) }

      assert_equal({ left_on: @tenant.today, left_on_source: "first_recorded" }, as_tenant { OrgGraph::PeopleCutover.leaving(@by_hand.reload) })
    end

    should "read the row's last update on the tenant's day, east of UTC" do
      day = Date.current + 100
      @tenant.update!(time_zone: "Pacific/Auckland")
      as_tenant { @by_hand.update_columns(hris_raw_data: nil, updated_at: day.to_time(:utc) + 19.hours) }

      travel_to(day.to_time(:utc) + 20.hours) do
        assert_equal({ left_on: day + 1, left_on_source: "first_recorded" }, as_tenant { OrgGraph::PeopleCutover.leaving(@by_hand.reload) })
      end
    end

    should "read the row's last update on the tenant's day, west of UTC" do
      day = Date.current + 100
      @tenant.update!(time_zone: "America/Los_Angeles")
      as_tenant { @by_hand.update_columns(hris_raw_data: nil, updated_at: day.to_time(:utc) + 2.hours) }

      travel_to(day.to_time(:utc) + 20.hours) do
        assert_equal({ left_on: day - 1, left_on_source: "row_updated" }, as_tenant { OrgGraph::PeopleCutover.leaving(@by_hand.reload) })
      end
    end

    should "leave on the cut-over date with no evidence, and count them" do
      as_tenant { @by_hand.update!(hris_raw_data: nil) }

      report = @cutover.run(apply: true)

      assert_equal [ Date.current.iso8601, "first_recorded" ], stream(@by_hand).sole.data.values_at(:left_on, :left_on_source)
      assert_equal({ "first_recorded" => 1 }, report.left_on_sources)
      as_tenant { assert_equal Date.current, OrgLeaver.find_by(person_id: @by_hand.id).left_on }
    end

    should "record an inactive row with no start as left on the cut-over day, after a start it never had" do
      as_tenant { @by_hand.update!(hris_raw_data: nil) }

      @cutover.run(apply: true)

      assert_equal [ "left", nil, Date.current.iso8601 ], stream(@by_hand).sole.data.values_at(:employment_status, :started_on, :left_on)
      held = as_tenant { OrgGraph::Repository.new.load_person(@by_hand.id) }
      assert_equal [ true, false, true ], [ held.left?, held.left_before_starting?, held.leaves_after_start? ]
    end

    should "show the same counts on a dry run and write nothing" do
      report = @cutover.run(apply: false)

      assert_equal({ "hris_termination_date" => 1 }, report.left_on_sources)
      assert_empty stream(@by_hand)
      as_tenant { assert_not OrgLeaver.exists?(person_id: @by_hand.id) }
    end

    should "leave an active person recorded from their row without a leaving date" do
      as_tenant { @by_hand.update!(status: "active") }

      report = @cutover.run(apply: true)

      recorded = stream(@by_hand).sole
      assert_equal "employed", recorded.data[:employment_status]
      assert_nil recorded.data[:left_on]
      assert_not recorded.data.key?(:left_on_source)
      assert_empty report.left_on_sources
    end
  end

  private

  # The lock a sync holds, from a session outside the test's transaction.
  def held_off_on_another_connection
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    connection = PG.connect(**config.slice(:host, :port, :password).compact, user: config[:username], dbname: config[:database])
    connection.exec_params("SELECT pg_advisory_lock_shared($1)", [ OrgGraph::PeopleCutover.lock_key(@tenant) ])
    connection
  end

  # Closing alone returns before the server ends the session and frees its lock.
  def release(connection)
    connection.exec_params("SELECT pg_advisory_unlock_shared($1)", [ OrgGraph::PeopleCutover.lock_key(@tenant) ])
    connection.close
  end

  def structure_stream = as_tenant { EventStreamNaming.org_structure_stream }

  def as_tenant(&block)
    ActsAsTenant.with_tenant(@tenant, &block)
  end

  def stream(person)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant: @tenant)).to_a
  end
end
