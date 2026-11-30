# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# A tenant's first HRIS sync cuts it over to the Org Graph before it writes
# anyone, in one transaction with the sync.
class Hris::FirstSyncTest < ActiveSupport::TestCase
  include RebuildLock

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @tenant.claim_hris_facts!
    @employees = JSON.parse(Rails.root.join("test/fixtures/files/hibob/people_search_response.json").read)["employees"]
    as_tenant do
      @framework = create(:framework_state)
      @engineer = create(:framework_role, code: "E", name: "Software Engineer")
      create(:framework_role, code: "EM", name: "Engineering Manager", track: "management")
      @e4 = create(:framework_level, role_id: @engineer.role_id, ordinal: 4, code: "E4", title: "SWE")
      create(:framework_level, role_id: @engineer.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
    end
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "cut a fresh tenant over, so its people arrive fed and the next sync runs as any other" do
    assert @tenant.hris_first_sync?

    sync

    @tenant.reload
    assert @tenant.org_graph_people_projected?
    assert @tenant.person_development_fed?
    assert_not @tenant.hris_first_sync?
    as_tenant do
      assert_equal %w[bob-001 bob-002 bob-003], Person.hris_managed.order(:external_id).pluck(:external_id)
      assert_equal Person.ids.sort, OrgGraph::Projections::PeopleColumns.recorded_person_ids(@tenant).sort
      assert PersonFrameworkAssignment.exists?(person_id: Person.find_by!(external_id: "bob-001").id)
    end

    second = sync
    assert_empty second[:errors]
    assert_equal 0, second[:created]
  end

  context "a tenant with people added by hand" do
    setup do
      as_tenant do
        admin = create(:tenant_user, tenant: @tenant, role: :admin, user: create(:user, email: "bob@example.com"))
        @bob = admin.ensure_person!
        @alice = create(:person, tenant: @tenant, name: "Alice Hand", email: "alice@example.com", job_title: "Engineer", manager: @bob)
        @dora = create(:person, tenant: @tenant, name: "Dora Hand", email: "dora@example.com", job_title: "Designer", manager: @bob)
        Rails.configuration.event_store.with_metadata(tenant_id: @tenant.id) do
          PersonDevelopment::CommandHandler.new.assign_to_framework(@alice.id, @framework.framework_id, @engineer.role_id, @e4.level_id)
        end
      end
    end

    should "adopt those HiBob holds by email and keep the rest as Espalia's" do
      sync(correlation_id: "first-sync-job")

      assert @tenant.reload.person_development_fed?
      as_tenant do
        assert_equal "bob-001", @alice.reload.external_id
        assert_equal "bob-002", @bob.reload.external_id
        assert_nil @dora.reload.hris_source
        assert_equal "active", @dora.status
        assert_equal @bob.id, @dora.manager_id
        assert_equal [ "espalia" ], OrgFactPeriod.where(subject_type: "person", subject_id: @dora.id).distinct.pluck(:provider)
        assert PersonFrameworkAssignment.exists?(person_id: @alice.id)
        assert_equal [ "first-sync-job" ], [ *stream_of(@dora), *stream_of(@alice) ].map { it.metadata[:correlation_id] }.uniq
      end
    end

    should "write nothing when the people cut-over refuses, and sync once the runbook is followed" do
      as_tenant { @dora.update_columns(manager_id: @dora.id) }
      before = Rails.configuration.event_store.read.backward.limit(1).first.event_id

      error = assert_raises(Hris::SyncRefused) { sync }

      assert_match(/would change manager_id for 1 people/, error.message)
      assert_match(Hris::SyncRefused::FIRST_SYNC_RUNBOOK, error.message)
      assert_not_includes error.message, @dora.id
      assert_nothing_written(before)

      follow_the_runbook
      sync

      @tenant.reload
      assert @tenant.person_development_fed?
      as_tenant { assert_equal "bob-001", @alice.reload.external_id }
    end
  end

  should "keep going past one person's failure, and keep none of that person's writes" do
    real = OrgGraph::CommandHandler.method(:new)
    failing = ->(*args, **kwargs) { FailsAfterWriting.new(real.call(*args, **kwargs), "bob-002") }

    result = OrgGraph::CommandHandler.stub(:new, failing) { sync }

    bob = as_tenant { Person.find_by!(external_id: "bob-002") }
    assert_equal [ bob.id ], result[:errors].pluck(:person_id)
    assert @tenant.reload.person_development_fed?
    assert @tenant.hris_config.last_synced_at
    assert_empty stream_of(bob)
    assert_not_empty stream_of(as_tenant { Person.find_by!(external_id: "bob-003") })

    assert_empty sync[:errors]
    assert_not_empty stream_of(bob)
  end

  should "write nothing when the Person Development cut-over refuses" do
    before = Rails.configuration.event_store.read.backward.limit(1).first.event_id
    refusal = OrgGraph::PersonDevelopmentCutover::Report.new(changes: {}, failed: {}, refusal: "1 people could not be read", applied: false)
    cutover = Object.new
    cutover.define_singleton_method(:run) { |**| refusal }

    error = OrgGraph::PersonDevelopmentCutover.stub(:new, cutover) { assert_raises(Hris::SyncRefused) { sync } }

    assert_match(/1 people could not be read/, error.message)
    assert_nothing_written(before)
  end

  should "take the cut-over lock on the connection that holds the sync's shared lock" do
    OrgGraph::PeopleCutover.hold_off(@tenant) do
      assert_nothing_raised { OrgGraph::PeopleCutover.new(@tenant).run(apply: false) }
    end
  end

  should "write nothing, and wait, while another job holds off the cut-over" do
    before = Rails.configuration.event_store.read.backward.limit(1).first.event_id
    sweeping = held_off_on_another_connection

    assert_raises(Hris::SyncDeferred) { sync }

    assert_nothing_written(before)
  ensure
    release(sweeping) if sweeping
  end

  should "write nothing while the Org Graph structure rebuilds, and cut over once it ends" do
    before = Rails.configuration.event_store.read.backward.limit(1).first.event_id

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      assert_raises(ProjectionVersion::Rebuilding) { sync }
      assert_nothing_written(before)
      replay(@tenant, OrgGraph::Projections::Structure)
    end

    sync
    assert @tenant.reload.person_development_fed?
  end

  private

  def sync(employees = @employees, correlation_id: nil)
    adapter = Hris::Hibob::Adapter.new(@tenant, correlation_id:)
    client = Minitest::Mock.new
    client.expect(:search_people, employees.deep_dup, show_inactive: true)
    adapter.instance_variable_set(:@client, client)
    as_tenant { adapter.sync_people }
  end

  # docs/runbooks/org-graph-people-cutover.md, "When the first HRIS sync refuses".
  def follow_the_runbook
    people = OrgGraph::PeopleCutover.new(@tenant)
    assert_not people.run(apply: false).applied
    assert people.run(apply: true, accept_stream: true).applied

    development = OrgGraph::PersonDevelopmentCutover.new(@tenant)
    dry_run = development.run(apply: false)
    assert development.run(apply: true, confirmation: dry_run.confirmation).applied
  end

  def assert_nothing_written(before)
    @tenant.reload
    assert_not @tenant.org_graph_people_projected?
    assert_not @tenant.person_development_fed?
    assert_nil @tenant.hris_config.last_synced_at
    as_tenant { assert_not Person.hris_managed.exists? }
    assert_empty Rails.configuration.event_store.read.from(before).to_a
  end

  # The lock a sweep holds, from a session outside the test's transaction.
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

  def stream_of(person)
    as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).to_a }
  end

  # Writes a person's facts, then meets a database error, which aborts the
  # transaction it runs in.
  class FailsAfterWriting < SimpleDelegator
    def initialize(handler, external_id)
      super(handler)
      @external_id = external_id
    end

    def sync_person(person_id, **)
      events = __getobj__.sync_person(person_id, **)
      return events unless Person.find(person_id).external_id == @external_id

      ActiveRecord::Base.connection.execute("SELECT 1 / 0")
    end
  end

  def as_tenant(&)
    ActsAsTenant.with_tenant(@tenant, &)
  end
end
