# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"
require_relative "../../support/org_graph_fixture"
require_relative "../../support/rebuild_race"
require_relative "../../support/two_connection_race"

# A write whose events a rebuilding projection reads is refused before it
# stores anything, or ends in the rebuilt table. Never stored and missing.
class Projections::RebuildGuardTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include RebuildRace
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  # Races a write against each projection the guard exempts. A write whose
  # stream lock the reset holds lands; the rest land or are refused. Either
  # way a rebuild after it ends where the race did.
  EXEMPT_RACES = {
    "account_grants/account_flags" => :race_account_flags,
    "tenant_settings/retention" => :race_retention,
    "tenant_planning_inputs/tables" => :race_planning_tables,
    "org_graph/people_columns" => :race_people_columns,
    "person_development/current_assessment" => :race_current_assessment,
    "frameworks/published_state" => :race_published_state
  }.freeze

  # Lets a write start while people_columns' reset holds one person's lock.
  module ObserveEachPerson
    def lock_person(person_id) = super.tap { Thread.current[RebuildRace::STEP_KEY]&.call("locking person #{person_id}") }
  end

  setup { @tenant = create(:tenant, org_graph_people_projected_at: Time.current) }
  teardown { purge(@tenant) if @tenant }

  context "the readers of an event" do
    should "come from each projection's handled events" do
      assert_equal %w[person_development/assessment_authority],
                   Projections::RebuildReaders.for([ PersonDevelopment::Events::ManagerRatingDelegated.new ])
      assert_equal %w[org_graph/unit_activity],
                   Projections::RebuildReaders.for([ AccountGrants::Events::OrgGraphEditorAdded.new ])
    end

    should "leave out a projection the guard exempts" do
      assert_empty Projections::RebuildReaders.for([ AccountGrants::Events::AccountRoleSet.new ])
    end
  end

  context "a projection the guard exempts" do
    should "have a race here" do
      assert_equal Projections::RebuildReaders::EXEMPT.keys.sort, EXEMPT_RACES.keys.sort
    end

    should "be one the replayer rebuilds its own way" do
      assert_equal Projections::Replayer::EXCEPTIONS.keys.sort, Projections::RebuildReaders::EXEMPT.keys.sort
    end

    EXEMPT_RACES.each do |name, race|
      should "end with a write that races its rebuild: #{name}" do
        send(race)
      end
    end
  end

  context "a write to an assessment" do
    setup { @people = record_managers(2) }

    should "be refused while a projection reading it rebuilds, storing nothing" do
      person_id, manager_id = @people.first
      outcome = write_during_rebuild(AUTHORITY) { change_manager(person_id, SecureRandom.uuid_v7) }

      assert_refused outcome, "This assessment is being rebuilt; try again in a minute."
      assert_equal manager_id, recorded_manager(person_id)
      assert_equal 1, manager_events(person_id)
    end

    should "end with the new manager or the old one refused, when a manager change takes its lock first" do
      person_id, old_manager = @people.first
      new_manager = SecureRandom.uuid_v7
      stored, release = Queue.new, Queue.new
      writer = Thread.new do
        on_own_connection do
          ActiveRecord::Base.transaction do
            change_manager(person_id, new_manager)
            stored << true
            release.pop
          end
        end
      end
      stored.pop(timeout: READ_TIMEOUT) or flunk("the manager change never stored: #{writer.join(1)&.value.inspect}")
      rebuilder = Thread.new { on_own_connection { rebuild(AUTHORITY) } }

      assert_nil rebuilder.join(1), "the rebuild waits for the manager change to commit"
      release << true
      [ writer, rebuilder ].each { it.join(READ_TIMEOUT * 3) or flunk("a thread never finished") }
      rebuilder.value
      assert_equal new_manager, recorded_manager(person_id)
      assert_not_equal old_manager, recorded_manager(person_id)
    ensure
      release&.<<(true)
    end
  end

  context "a write to a framework" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @author_id = create(:person, tenant: @tenant).id.to_s
        @framework_id, cap_id = create_framework
        @suggestion_id = SecureRandom.uuid_v7
        @frameworks = Frameworks::CommandHandler.new
        @frameworks.suggest_edit(@framework_id, @suggestion_id, "capability", cap_id, "description",
                                 "Weighs long-term impact", @author_id, mode: :suggesting)
        comment
      end
    end

    should "be refused while a projection reading it rebuilds" do
      outcome = write_during_rebuild(Frameworks::Projections::SuggestionThread) { comment }

      assert_refused outcome, "This framework is being rebuilt; try again in a minute."
      assert_equal 1, ActsAsTenant.with_tenant(@tenant) { FrameworkState::SuggestionComment.count }
    end
  end

  context "a write to a cycle" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @cycles = AssessmentCycles::CommandHandler.new
        @cycle_id = SecureRandom.uuid_v7
        @cycles.define_cycle(@cycle_id, SecureRandom.uuid_v7, "Q1", "regular", 1, defined_by: create(:person, tenant: @tenant).id)
      end
    end

    should "be refused while a projection reading it rebuilds" do
      outcome = write_during_rebuild(AssessmentCycles::Projections::CurrentState) { @cycles.rename_cycle(@cycle_id, "Q2") }

      assert_refused outcome, "Assessment cycles are being rebuilt; try again in a minute."
      assert_equal "Q1", AssessmentCycle.unscoped.find_by!(cycle_id: @cycle_id).name
    end
  end

  context "a write to the tenant's grants" do
    setup do
      @org = build_org_graph(@tenant)
      @account = create(:tenant_user, tenant: @tenant, person: @org[:ada])
    end

    should "be refused while a projection reading it rebuilds" do
      outcome = write_during_rebuild(OrgGraph::Projections::UnitActivity) do
        AccountGrants::CommandHandler.new.add(:org_graph_editor, @account)
      end

      assert_refused outcome, "These settings are being rebuilt; try again in a minute."
      assert_not @account.reload.org_graph_editor?
    end
  end

  context "a write to a person's Org Graph facts" do
    setup do
      @org = build_org_graph(@tenant)
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::Repository.new.with_person(@org[:ada].id) { it.leave(provider: "espalia", effective_on: Date.yesterday) }
      end
    end

    should "be refused while a projection reading it in another context rebuilds" do
      stream = EventStreamNaming.person_stream(@org[:ada].id, tenant: @tenant)
      before = Rails.configuration.event_store.read.stream(stream).count
      outcome = write_during_rebuild(PersonDevelopment::Projections::EvidenceRequests) do
        OrgGraph::Repository.new.with_person(@org[:ada].id) { it.forget(effective_on: Date.current, reason: "retention") }
      end

      assert_refused outcome, "The Org Graph is being rebuilt; try again in a minute."
      assert_equal before, Rails.configuration.event_store.read.stream(stream).count
    end
  end

  [ Frameworks::Projections::SuggestionThread, AssessmentCycles::Projections::CurrentState,
    OrgGraph::Projections::UnitActivity, AccountGrants::Projections::AccountFlags,
    TenantSettings::Projections::Retention, OrgGraph::Projections::PeopleColumns ].each { it.prepend(RebuildRace::ObserveEachEvent) }
  OrgGraph::Repository.prepend(ObserveEachPerson)

  private

  AUTHORITY = PersonDevelopment::Projections::AssessmentAuthority

  def race_account_flags
    admin = create(:tenant_user, tenant: @tenant, role: :admin)
    member = create(:tenant_user, tenant: @tenant)
    assert_write_lands_during_rebuild(AccountGrants::Projections::AccountFlags) do
      AccountGrants::CommandHandler.new.set_role(member, :admin, set_by_id: admin.person_id)
    end
  end

  def race_retention
    settings = -> { TenantSettings::CommandHandler.new(@tenant) }
    ActsAsTenant.with_tenant(@tenant) { settings.call.set_retention_period(6) }
    assert_write_lands_during_rebuild(TenantSettings::Projections::Retention) { settings.call.set_retention_period(5) }
  end

  def race_planning_tables
    ActsAsTenant.with_tenant(@tenant) { add_planning_input!(:reference_currencies, currency: "AUD") }
    assert_write_lands_during_rebuild(TenantPlanningInputs::Projections::Tables) do
      add_planning_input!(:budget_lines, starts_on: "2026-01-01", ends_on: "2026-12-31", origin: "new", amount: 1_000, currency: "AUD", period: "year")
    end
  end

  def race_people_columns
    org = build_org_graph(@tenant)
    assert_refused_or_reflected(OrgGraph::Projections::PeopleColumns) do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .change_title(org[:dot].id, "Staff Engineer", provider: "espalia", effective_on: "2026-06-01")
    end
  end

  def race_current_assessment
    framework_id = SecureRandom.uuid_v7
    assign = ->(person) { PersonDevelopment::CommandHandler.new.assign_to_framework(person.id, framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7) }
    ActsAsTenant.with_tenant(@tenant) { assign.call(create(:person, tenant: @tenant)) }
    joiner = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    assert_refused_or_reflected(PersonDevelopment::Projections::CurrentAssessment) { assign.call(joiner) }
  end

  def race_published_state
    framework_id = ActsAsTenant.with_tenant(@tenant) { create_framework.first }
    assert_refused_or_reflected(Frameworks::Projections::PublishedState) do
      Frameworks::CommandHandler.new.rename_framework(framework_id, "Renamed")
    end
  end

  def assert_refused_or_reflected(projection_class, &write)
    before = snapshot_read_models(projection_class, @tenant)
    outcome = write_during_rebuild(projection_class, &write)
    raced = snapshot_read_models(projection_class, @tenant)
    rebuild(projection_class)

    assert_equal raced, snapshot_read_models(projection_class, @tenant), "a rebuild after the write ends where the race did"
    if outcome == :written
      assert_not_equal before, raced, "the write changes #{projection_class::PROJECTION_NAME}"
    else
      assert_kind_of ProjectionVersion::Rebuilding, outcome
    end
  end

  def create_framework
    framework_id, category_id, capability_id = Array.new(3) { SecureRandom.uuid_v7 }
    handler = Frameworks::CommandHandler.new
    handler.create_framework(framework_id, "Test Framework")
    handler.add_capability_category(framework_id, category_id, "Thinking", ordinal: 1)
    handler.add_capability(framework_id, capability_id, SecureRandom.uuid_v7, category_id, "Strategic Thinking")
    [ framework_id, capability_id ]
  end

  def comment
    @frameworks.comment_on_suggestion(@framework_id, @suggestion_id, SecureRandom.uuid_v7, body: "Is this right?", author_id: @author_id)
  end

  def record_managers(count)
    @framework_id = SecureRandom.uuid_v7
    Array.new(count) { [ SecureRandom.uuid_v7, SecureRandom.uuid_v7 ] }.to_h.each do |person_id, manager_id|
      record_on_assessment(AUTHORITY, person_id, PersonDevelopment::Events::ReportingManagerRecorded,
        manager_id:, previous_manager_id: nil, source: "hris")
    end
  end

  def change_manager(person_id, manager_id)
    PersonDevelopment::CommandHandler.new.record_reporting_manager(person_id, @framework_id, manager_id)
  end

  def recorded_manager(person_id)
    RecordedReportingManager.unscoped.find_by!(tenant_id: @tenant.id, person_id:, framework_id: @framework_id).manager_id
  end

  def manager_events(person_id)
    stream = EventStreamNaming.person_development_stream(person_id, @framework_id, tenant: @tenant)
    Rails.configuration.event_store.read.stream(stream).of_type(PersonDevelopment::Events::ReportingManagerRecorded).count
  end

  def on_own_connection(&)
    ActiveRecord::Base.connection_pool.with_connection { ActsAsTenant.with_tenant(@tenant, &) }
  end

  def assert_refused(outcome, message)
    assert_kind_of ProjectionVersion::Rebuilding, outcome, "the write went ahead during the rebuild"
    assert_equal message, outcome.message
  end
end
