# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"
require_relative "../../support/advisory_lock_spy"

# A tenant's first HRIS sync cuts it over to the Org Graph before it writes
# anyone, in a short transaction of its own, and then syncs as usual.
class Hris::FirstSyncTest < ActiveSupport::TestCase
  include RebuildLock
  include AdvisoryLockSpy

  UUID = /\h{8}-\h{4}-\h{4}-\h{4}-\h{12}/
  STAMPS = %w[id tenant_id created_at updated_at learned_at superseded_at event_id learned_by_event_id superseded_by_event_id
              changed_at checked_at confirmed_at correlation_id causation_id occurred_at hris_raw_data].freeze

  setup do
    @employees = JSON.parse(Rails.root.join("test/fixtures/files/hibob/people_search_response.json").read)["employees"]
    @tenant = connected_tenant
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

  context "a first sync on a day UTC has not reached, or has passed" do
    [ [ "America/Los_Angeles", "in the tenant's evening, west of UTC", 2.hours ],
      [ "Pacific/Auckland", "in the tenant's morning, east of UTC", 20.hours ] ].each do |zone, moment, utc_time|
      should "record everyone on the tenant's day and restate no fact, #{moment}" do
        @tenant.update!(time_zone: zone)
        day = Date.current + 3

        travel_to(day.to_time(:utc) + utc_time) do
          by_hand = add_by_hand(@tenant)
          sync
          create(:person, tenant: @tenant, email: "late@example.com", job_title: "Designer")
          signed_in = create(:tenant_user, tenant: @tenant, user: create(:user, email: "late@example.com")).ensure_person!

          as_tenant do
            people = [ *Person.where(external_id: %w[bob-001 bob-002 bob-003]), *by_hand, signed_in ].uniq
            events = people.flat_map { stream_of(it) }
            assert_equal [ @tenant.today.iso8601 ] * people.size, events.grep(OrgGraph::Events::PersonRecorded).map { it.data[:effective_on].to_s }
            assert_equal @tenant.today.iso8601, events.map { it.data[:effective_on].to_s }.max
            assert_empty people.flat_map { repeated_facts(stream_of(it)) }
            assert_equal "Designer", OrgGraph::Repository.new.load_person(signed_in.id).fact(:title)
          end
        end
      end
    end
  end

  should "try the cut-over key, then take the structure's lock, then the tenant's row, when it cuts over" do
    taken = locks_taken { sync }

    assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ], [ as_tenant { EventStreamNaming.org_structure_stream }, false ],
                   [ :tenant_row, "NO KEY UPDATE" ] ], taken.first(3)
  end

  context "a tenant with people added by hand" do
    setup { @bob, @alice, @dora = add_by_hand(@tenant) }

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

    should "cut over with an assigned person Espalia holds, leaving their manager for the next sweep" do
      framework_id = as_tenant { FrameworkState::Framework.sole.framework_id }
      as_tenant do
        e4 = FrameworkState::Level.find_by!(code: "E4")
        Rails.configuration.event_store.with_metadata(tenant_id: @tenant.id) do
          PersonDevelopment::CommandHandler.new.assign_to_framework(@dora.id, framework_id, e4.role_id, e4.level_id)
        end
      end
      dora_events = -> { as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_development_stream(@dora.id, framework_id)).map(&:event_id) } }
      before = dora_events.call

      assert_empty sync[:errors]

      assert @tenant.reload.person_development_fed?
      assert_equal before, dora_events.call
      as_tenant { assert_nil RecordedReportingManager.find_by(person_id: @dora.id, framework_id:) }

      OrgGraph::PersonDevelopmentSweepJob.perform_now(@tenant)

      as_tenant { assert_equal @bob.id, RecordedReportingManager.find_by!(person_id: @dora.id, framework_id:).manager_id }
    end

    should "write nothing when the people cut-over refuses, and sync once the runbook is followed" do
      as_tenant { @dora.update_columns(manager_id: @dora.id) }
      before = Rails.configuration.event_store.read.backward.limit(1).first.event_id

      error = assert_raises(Hris::SyncRefused) { sync }

      assert_match(/would change manager_id for 1 person/, error.message)
      assert_match(Hris::SyncRefused::FIRST_SYNC_RUNBOOK, error.message)
      assert_not_includes error.message, @dora.id
      assert_nothing_written(before)

      @tenant.note_hris_first_sync_stopped!("refused")
      follow_the_runbook
      sync

      @tenant.reload
      assert @tenant.person_development_fed?
      assert_nil @tenant.hris_config.first_sync_stopped, "a sync that finishes clears the note"
      assert_nil @tenant.hris_first_sync_stopped
      as_tenant { assert_equal "bob-001", @alice.reload.external_id }
    end
    should "finish a first sync that stopped after the cut-over as a fed tenant's sync, ending as an unbroken one does" do
      stopped = adapter_for(@tenant)
      stopped.define_singleton_method(:sync_passes) { |*| raise "stopped after the cut-over" }
      assert_raises(RuntimeError) { as_tenant { stopped.sync_people } }

      @tenant.reload
      assert @tenant.org_graph_people_projected?
      assert @tenant.person_development_fed?
      assert_nil @tenant.hris_config.last_synced_at
      assert_not @tenant.hris_first_sync?
      as_tenant { assert_not Person.hris_managed.exists? }

      assert_empty sync[:errors]

      unbroken = twin { sync(tenant: it) }
      cut_over_by_hand = twin do |tenant|
        cut_over_by_hand(tenant)
        sync(tenant:)
      end
      assert_equal state(unbroken), state(@tenant)
      assert_equal state(unbroken), state(cut_over_by_hand)
    end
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

    taken = locks_taken { assert_raises(Hris::SyncDeferred) { sync } }

    assert_equal [ [ :try_key, OrgGraph::PeopleCutover.lock_key(@tenant) ] ], taken, "a first sync that will wait took a lock first"
    assert_nothing_written(before)
  ensure
    release(sweeping) if sweeping
  end

  should "sync as any cut-over tenant once cut over while HiBob answered, though another job holds off cut-overs" do
    adapter = hand_in(Hris::Hibob::Adapter.new(@tenant), Struct.new(:test, :employees) do
      def search_people(**) = employees.deep_dup.tap { test.send(:cut_over_by_hand, test.instance_variable_get(:@tenant)) }
    end.new(self, @employees))
    adapter.define_singleton_method(:cut_over_lock) { false }

    result = ActsAsTenant.with_tenant(@tenant) { adapter.sync_people }

    assert_empty result[:errors]
    as_tenant { assert_equal %w[bob-001 bob-002 bob-003], Person.hris_managed.order(:external_id).pluck(:external_id) }
  end

  should "write nothing and call HiBob for nothing while the Org Graph structure rebuilds, and cut over once it ends" do
    before = Rails.configuration.event_store.read.backward.limit(1).first.event_id
    adapter = hand_in(Hris::Hibob::Adapter.new(@tenant), Minitest::Mock.new)

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      assert_raises(Hris::SyncDeferred) { ActsAsTenant.with_tenant(@tenant) { adapter.sync_people } }
      assert_nothing_written(before)
      replay(@tenant, OrgGraph::Projections::Structure)
    end

    sync
    assert @tenant.reload.person_development_fed?
  end

  should "call HiBob only outside every transaction the sync opens" do
    team = SecureRandom.uuid_v7
    as_tenant do
      Rails.configuration.event_store.with_metadata(tenant_id: @tenant.id) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.define_taxonomy([ { level_id: team, name: "Team" } ], effective_on: Date.current)
        structure.set_level_provider(team, "hibob", field: "work.department", effective_on: Date.current)
      end
    end
    client = WatchedClient.new(@employees)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    adapter.instance_variable_set(:@client, client)
    outside = ActiveRecord::Base.connection.open_transactions

    as_tenant { adapter.sync_people }

    assert @tenant.reload.person_development_fed?
    assert_equal %i[get_fields search_people], client.calls.map(&:first)
    assert_equal [ outside ], client.calls.map(&:last).uniq
    as_tenant { assert OrgUnit.live.exists?(level_id: team, external_ref: "work.department/Engineering") }
  end

  private

  def connected_tenant
    tenant = create(:tenant, :with_hibob_config)
    tenant.claim_hris_facts!
    ActsAsTenant.with_tenant(tenant) do
      create(:framework_state)
      engineer = create(:framework_role, code: "E", name: "Software Engineer")
      create(:framework_role, code: "EM", name: "Engineering Manager", track: "management")
      create(:framework_level, role_id: engineer.role_id, ordinal: 4, code: "E4", title: "SWE")
      create(:framework_level, role_id: engineer.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
    end
    tenant
  end

  # Bob, the admin, signed in before HiBob was connected. Alice was added by
  # hand with an assignment; Dora is someone HiBob does not know.
  def add_by_hand(tenant)
    @bob_user ||= create(:user, email: "bob@example.com")
    ActsAsTenant.with_tenant(tenant) do
      bob = create(:tenant_user, tenant:, role: :admin, user: @bob_user).ensure_person!
      alice = create(:person, tenant:, name: "Alice Hand", email: "alice@example.com", job_title: "Engineer", manager: bob)
      dora = create(:person, tenant:, name: "Dora Hand", email: "dora@example.com", job_title: "Designer", manager: bob)
      e4 = FrameworkState::Level.find_by!(code: "E4")
      Rails.configuration.event_store.with_metadata(tenant_id: tenant.id) do
        PersonDevelopment::CommandHandler.new.assign_to_framework(alice.id, FrameworkState::Framework.sole.framework_id, e4.role_id, e4.level_id)
      end
      [ bob, alice, dora ]
    end
  end

  def twin
    tenant = connected_tenant
    add_by_hand(tenant)
    yield tenant
    tenant
  end

  def adapter_for(tenant, employees = @employees, correlation_id: nil)
    adapter = Hris::Hibob::Adapter.new(tenant, correlation_id:)
    client = Minitest::Mock.new
    client.expect(:search_people, employees.deep_dup, show_inactive: true)
    hand_in(adapter, client)
  end

  def sync(employees = @employees, tenant: @tenant, correlation_id: nil)
    adapter = adapter_for(tenant, employees, correlation_id:)
    ActsAsTenant.with_tenant(tenant) { adapter.sync_people }
  end

  # The state-diff exploration's "cut over, then sync" order, by the runbooks.
  def cut_over_by_hand(tenant)
    assert OrgGraph::PeopleCutover.new(tenant).run(apply: true).applied
    development = OrgGraph::PersonDevelopmentCutover.new(tenant)
    assert development.run(apply: true, confirmation: development.run(apply: false).confirmation).applied
  end

  # Each table a sync or cut-over writes, with ids as the names they stand for.
  def state(tenant)
    ActsAsTenant.with_tenant(tenant) do
      labels = Person.all.to_h { [ it.id, it.email ] }
                     .merge(FrameworkState::Role.all.to_h { [ it.role_id, it.code ] })
                     .merge(FrameworkState::Level.all.to_h { [ it.level_id, it.code ] })
                     .merge(FrameworkState::Framework.all.to_h { [ it.framework_id, "framework" ] })
                     .merge(OrgUnit.all.to_h { [ it.id, it.name ] })
      tables = { people: Person, assignments: PersonFrameworkAssignment, reporting_managers: RecordedReportingManager,
                 fact_periods: OrgFactPeriod, fact_ages: OrgFactAge, leavers: OrgLeaver, memberships: OrgMembership,
                 tenant_users: TenantUser }
      rows = tables.transform_values do |model|
        model.all.map { |row| row.attributes.then { it.merge("superseded" => !it["superseded_at"].nil?).except(*STAMPS) } }
      end
      JSON.parse(JSON.generate(rows).gsub(UUID) { labels.fetch(it, "<uuid>") }).transform_values { it.sort_by(&:to_json) }
    end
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

  # Title and manager changes that restate the value and provider already in force.
  def repeated_facts(events)
    held = {}
    events.filter_map do |event|
      recorded = event.is_a?(OrgGraph::Events::PersonRecorded)
      keys = recorded ? %i[title manager_id] : event.data.keys & %i[title manager_id]
      supplied = keys.index_with { [ event.data[it], event.data[:provider] ] }
      repeated = keys.select { held[it] == supplied[it] } unless recorded
      held.merge!(supplied)
      [ event.class, repeated ] if repeated.present?
    end
  end

  def stream_of(person)
    as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).to_a }
  end

  # Notes each call to HiBob, and how many transactions were open for it.
  class WatchedClient
    attr_reader :calls

    def initialize(employees)
      @employees = employees
      @calls = []
    end

    def search_people(**)
      watch(:search_people)
      @employees.deep_dup
    end

    def get_fields
      watch(:get_fields)
      [ { "id" => "work.department", "jsonPath" => "work.department", "name" => "Department", "type" => "text", "categoryId" => "work" } ]
    end

    def get_named_lists
      watch(:get_named_lists)
      []
    end

    private

    def watch(name) = @calls << [ name, ActiveRecord::Base.connection.open_transactions ]
  end

  def as_tenant(&)
    ActsAsTenant.with_tenant(@tenant, &)
  end
end
