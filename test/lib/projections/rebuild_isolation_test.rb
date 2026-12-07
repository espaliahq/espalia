# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"
require_relative "../../support/two_connection_race"
require_relative "../../support/org_graph_fixture"

# Rebuilds one projection as Projections::Replayer.rebuild does, and after its
# reset and each event it applies, reads the projection's rows on another
# connection. That reader must see the rows as they stood before the rebuild,
# which are also the rows it ends with, at every step.
#
# The rows commit here, so the other connection can see them; teardown purges
# the tenant.
class Projections::RebuildIsolationTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include TwoConnectionRace
  include OrgGraphFixture

  self.use_transactional_tests = false

  STEP_KEY = :rebuild_isolation_after_step
  READ_TIMEOUT = 10

  RESETS = %i[reset! reset_stream! reset_unbacked!].freeze

  module ObserveEachEvent
    def call(event) = super.tap { Thread.current[STEP_KEY]&.call("applying #{event.event_type}") }
  end

  setup { @tenant = create(:tenant, org_graph_people_projected_at: Time.current) }
  teardown { purge(@tenant) if @tenant }

  context "org_graph/structure" do
    setup { build_org_graph(@tenant) }

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild OrgGraph::Projections::Structure
    end
  end

  context "org_graph/members" do
    setup { build_org_graph(@tenant) }

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild OrgGraph::Projections::Members
    end
  end

  context "org_graph/history" do
    setup { @org = build_org_graph(@tenant) }

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild OrgGraph::Projections::History
    end

    should "refuse a change to a kind while it rebuilds" do
      outcome = write_during_rebuild(OrgGraph::Projections::History) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .define_taxonomy([ { level_id: @org[:team], name: "Group" } ], effective_on: "2026-02-01")
      end

      assert_kind_of ProjectionVersion::Rebuilding, outcome
    end

    should "take a change to a person while it rebuilds, ending as a rebuild after it ends" do
      assert_write_lands_during_rebuild(OrgGraph::Projections::History) do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .change_title(@org[:ada].id, "Director", provider: "espalia", effective_on: "2026-06-01")
      end
    end
  end

  context "person_development/current_assessment" do
    setup do
      @framework_id = SecureRandom.uuid_v7
      @cycle_id = SecureRandom.uuid_v7
      @capability = SecureRandom.uuid_v7
      record(AssessmentCycles::Projections::CurrentState, AssessmentCycles::Events::CycleDefined,
        EventStreamNaming.assessment_cycle_stream(@cycle_id, tenant: @tenant),
        cycle_id: @cycle_id, framework_id: @framework_id, framework_version: 1, name: "Q1", cycle_type: "regular", defined_by: nil)
      Array.new(2) { SecureRandom.uuid_v7 }.each { assess(it) }
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild PersonDevelopment::Projections::CurrentAssessment
    end
  end

  context "person_development/assessment_authority" do
    setup do
      @framework_id = SecureRandom.uuid_v7
      authority = PersonDevelopment::Projections::AssessmentAuthority
      Array.new(2) { SecureRandom.uuid_v7 }.each do |person_id|
        manager_id = SecureRandom.uuid_v7
        record_on_assessment(authority, person_id, PersonDevelopment::Events::ReportingManagerRecorded,
          manager_id:, previous_manager_id: nil, source: "hris")
        record_on_assessment(authority, person_id, PersonDevelopment::Events::ManagerRatingDelegated,
          delegate_person_id: SecureRandom.uuid_v7, granted_by_id: manager_id, expires_at: nil, reason: "seconded")
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild PersonDevelopment::Projections::AssessmentAuthority
    end
  end

  context "person_development/evidence_requests" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        assessee, requestee = create_list(:person, 2, tenant: @tenant)
        framework_id = SecureRandom.uuid_v7
        cycle_id = SecureRandom.uuid_v7
        handler = PersonDevelopment::CommandHandler.new
        handler.assign_to_framework(assessee.id, framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
        cycles = AssessmentCycles::CommandHandler.new
        cycles.define_cycle(cycle_id, framework_id, "Q1", "regular", 1, defined_by: assessee.id)
        cycles.enroll(cycle_id, assessee.id, enrolled_by: assessee.id)
        2.times do
          handler.request_evidence(assessee.id, framework_id, SecureRandom.uuid_v7,
            requested_by_id: assessee.id, requestee_person_id: requestee.id,
            capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 3, message: "Please help")
        end
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild PersonDevelopment::Projections::EvidenceRequests
    end
  end

  context "assessment_cycles/current_state" do
    setup do
      cycle_id = SecureRandom.uuid_v7
      framework_id = SecureRandom.uuid_v7
      stream = EventStreamNaming.assessment_cycle_stream(cycle_id, tenant: @tenant)
      current_state = AssessmentCycles::Projections::CurrentState
      record(current_state, AssessmentCycles::Events::CycleDefined, stream,
        cycle_id:, framework_id:, framework_version: 1, name: "Q1", cycle_type: "regular", defined_by: nil)
      2.times do
        record(current_state, AssessmentCycles::Events::PersonEnrolled, stream,
          cycle_id:, person_id: SecureRandom.uuid_v7, framework_id:, framework_version: 1, enrolled_by: nil)
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild AssessmentCycles::Projections::CurrentState
    end
  end

  context "assessment_cycles/calibration_sessions" do
    setup do
      session_id = SecureRandom.uuid_v7
      facilitator_id = SecureRandom.uuid_v7
      stream = EventStreamNaming.calibration_session_stream(session_id, tenant: @tenant)
      sessions = AssessmentCycles::Projections::CalibrationSessions
      record(sessions, AssessmentCycles::Events::CalibrationSessionDefined, stream,
        session_id:, cycle_id: SecureRandom.uuid_v7, framework_id: SecureRandom.uuid_v7, framework_version: 2,
        name: "Engineering calibration", facilitator_id:, participant_ids: [ SecureRandom.uuid_v7 ],
        calibrant_person_ids: Array.new(2) { SecureRandom.uuid_v7 }, defined_by: facilitator_id)
      record(sessions, AssessmentCycles::Events::CalibrationCalibrantAdded, stream,
        session_id:, person_id: SecureRandom.uuid_v7, added_by: facilitator_id)
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild AssessmentCycles::Projections::CalibrationSessions
    end
  end

  context "frameworks/published_state" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        handler = Frameworks::CommandHandler.new
        2.times do
          framework_id = SecureRandom.uuid_v7
          handler.create_framework(framework_id, "Test Framework")
          handler.add_capability_category(framework_id, SecureRandom.uuid_v7, "Craft")
        end
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild Frameworks::Projections::PublishedState
    end
  end

  context "team_planning/plan_members" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        start_plan
        colleague = create(:person, tenant: @tenant)
        create(:tenant_user, tenant: @tenant, person: colleague)
        @planning.add_member(@plan_id, colleague.id, role: "viewer")
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild TeamPlanning::Projections::PlanMembers
    end
  end

  context "team_planning/scenarios" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        start_plan
        @q1 = fork_step(@plan_id, "Q1", ends_on: "2027-03-31")
        fork_step(@q1, "Q2")
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild TeamPlanning::Projections::Scenarios
    end

    should "refuse a write to the plan while it rebuilds, and take it after" do
      rename = -> { @planning.rename_scenario(@plan_id, @q1, name: "Renamed") }

      assert_refused_for_plan write_during_rebuild(TeamPlanning::Projections::Scenarios, &rename)
      ActsAsTenant.with_tenant(@tenant, &rename)
      assert_equal "Renamed", TeamPlanningScenario.find(@q1).name.reveal
    end
  end

  context "team_planning/overrides" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @planner = start_plan
        @q1 = fork_step(@plan_id, "Q1")
        [ @planner, create(:person, tenant: @tenant) ].each { set_level(it, "4") }
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild TeamPlanning::Projections::Overrides
    end

    should "refuse a write to the plan while it rebuilds, and take it after" do
      change = -> { TeamPlanningOverride.find_by!(scenario_id: @q1, subject_id: @planner.id).event_id }
      first = change.call
      outcome = write_during_rebuild(TeamPlanning::Projections::Overrides) { set_level(@planner, "5") }

      assert_refused_for_plan outcome
      assert_equal first, change.call
      ActsAsTenant.with_tenant(@tenant) { set_level(@planner, "5") }
      assert_not_equal first, change.call
    end
  end

  context "tenant_planning_inputs/tables" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        add_planning_input!(:reference_currencies, currency: "AUD")
        add_planning_input!(:exchange_rates, from_currency: "NZD", to_currency: "AUD", rate: "0.9", applies_from: "2026-07-01")
        band = PayBand.new(location: "Testonia", currency: "AUD", period: "year", minimum: 1, midpoint: 2, maximum: 3).tap { it.match_on }
        save_planning_input!(:pay_bands, band)
      end
    end

    should "show another connection the rows it ends with, at every step" do
      assert_unseen_mid_rebuild TenantPlanningInputs::Projections::Tables
    end

    should "take a write while it rebuilds, ending as a rebuild after it ends" do
      assert_write_lands_during_rebuild(TenantPlanningInputs::Projections::Tables) do
        add_planning_input!(:budget_lines, starts_on: "2026-01-01", ends_on: "2026-12-31", origin: "new", amount: 1_000, currency: "AUD", period: "year")
      end
    end
  end

  [ OrgGraph::Projections::Structure, OrgGraph::Projections::Members, OrgGraph::Projections::History,
    PersonDevelopment::Projections::CurrentAssessment, PersonDevelopment::Projections::AssessmentAuthority,
    PersonDevelopment::Projections::EvidenceRequests, AssessmentCycles::Projections::CurrentState,
    AssessmentCycles::Projections::CalibrationSessions, Frameworks::Projections::PublishedState,
    TeamPlanning::Projections::PlanMembers, TeamPlanning::Projections::Scenarios, TeamPlanning::Projections::Overrides,
    TenantPlanningInputs::Projections::Tables ].each { it.prepend(ObserveEachEvent) }

  private

  def assert_unseen_mid_rebuild(projection_class)
    before = snapshot_read_models(projection_class, @tenant)
    assert before.values.any?(&:present?), "the setup gives #{projection_class::PROJECTION_NAME} rows to rebuild"

    steps = rebuild_watching(projection_class)

    assert_equal before, snapshot_read_models(projection_class, @tenant), "the rebuild ends with the rows it began with"
    assert_operator steps.size, :>, 1
    steps.each { |step, seen| assert_equal before, seen, "after #{step}, another connection saw rows the rebuild doesn't end with" }
  end

  def assert_write_lands_during_rebuild(projection_class, &write)
    before = snapshot_read_models(projection_class, @tenant)

    assert_equal :written, write_during_rebuild(projection_class, &write)
    landed = snapshot_read_models(projection_class, @tenant)
    assert_not_equal before, landed, "the write changes #{projection_class::PROJECTION_NAME}"
    rebuild(projection_class)
    assert_equal snapshot_read_models(projection_class, @tenant), landed, "a rebuild after the write ends where the race did"
  end

  def rebuild_watching(projection_class)
    steps = []
    Thread.current[STEP_KEY] = ->(step) { steps << [ step, read_elsewhere(projection_class) ] }
    rebuild(projection_class)
    steps
  ensure
    Thread.current[STEP_KEY] = nil
  end

  # Starts the write on another connection once the rebuild has reset, and
  # waits for it only once the rebuild ends, as a write may wait on its locks.
  #
  # @return [:written, ProjectionVersion::Rebuilding]
  def write_during_rebuild(projection_class, &write)
    writer = nil
    Thread.current[STEP_KEY] = lambda do |_step|
      writer ||= Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { ActsAsTenant.with_tenant(@tenant, &write) }
        :written
      rescue ProjectionVersion::Rebuilding => e
        e
      end
      writer.join(0.5)
    end
    rebuild(projection_class)
    writer.join(READ_TIMEOUT) or flunk("the write to #{projection_class::PROJECTION_NAME} never ended")
    writer.value
  ensure
    Thread.current[STEP_KEY] = nil
  end

  def rebuild(projection_class)
    ProjectionVersion.with_operation_lock(projection_class::PROJECTION_NAME, tenant: @tenant) do
      observing_resets(projection_class) { Projections::Replayer.rebuild(projection_class:, tenant: @tenant) }
    end
  end

  # Stubbed for the one rebuild, as other tests stub the same resets.
  def observing_resets(projection_class, &rebuild)
    RESETS.select { projection_class.respond_to?(it) }.reduce(rebuild) do |inner, name|
      reset = projection_class.method(name)
      observed = ->(*args, **kwargs) { reset.call(*args, **kwargs).tap { Thread.current[STEP_KEY]&.call(name.to_s) } }
      proc { projection_class.stub(name, observed, &inner) }
    end.call
  end

  def read_elsewhere(projection_class)
    reader = Thread.new { ActiveRecord::Base.connection_pool.with_connection { snapshot_read_models(projection_class, @tenant) } }
    reader.join(READ_TIMEOUT) or flunk("another connection's read of #{projection_class::PROJECTION_NAME} waited on the rebuild")
    reader.value
  end

  def assert_refused_for_plan(outcome)
    assert_kind_of ProjectionVersion::Rebuilding, outcome, "the write went ahead while the plan's tables rebuilt"
    assert_equal TeamPlanning::Repository::REBUILDING, outcome.message
  end

  def set_level(person, level)
    @planning.set_change(@plan_id, TeamPlanning::Events::LevelSet, scenario_id: @q1, subject_id: person.id, end_state: { level: })
  end

  def assess(person_id)
    current_assessment = PersonDevelopment::Projections::CurrentAssessment
    record_on_assessment(current_assessment, person_id, PersonDevelopment::Events::PersonAssignedToFramework,
      person_id:, framework_id: @framework_id, role_id: SecureRandom.uuid_v7, level_id: SecureRandom.uuid_v7)
    record_on_assessment(current_assessment, person_id, PersonDevelopment::Events::JoinedAssessmentCycle,
      cycle_id: @cycle_id, framework_version: 1)
    record_on_assessment(current_assessment, person_id, PersonDevelopment::Events::SelfRated,
      cycle_id: @cycle_id, capability_stable_id: @capability, level_ordinal: 2, frequency: "consistent", source: "human")
  end

  def record_on_assessment(projection_class, person_id, event_class, **data)
    stream = EventStreamNaming.person_development_stream(person_id, @framework_id, tenant: @tenant)
    record(projection_class, event_class, stream, metadata: { person_id:, framework_id: @framework_id }, **data)
  end

  def record(projection_class, event_class, stream, metadata: {}, **data)
    event = event_class.new(data:, metadata: metadata.merge(tenant_id: @tenant.id))
    Rails.configuration.event_store.append(event, stream_name: stream)
    projection_class.new.call(event)
  end

  def start_plan
    planner = create(:person, tenant: @tenant)
    user = create(:user)
    tenant_user = create(:tenant_user, tenant: @tenant, user:, person: planner, role: :admin)
    @planning = TeamPlanning::CommandHandler.new(actor: AuthorizationContext.new(user:, tenant_user:, person: planner))
    @plan_id = SecureRandom.uuid_v7
    @planning.create_plan(@plan_id, name: "Next year", base_on: "2027-01-01")
    planner
  end

  def fork_step(parent_id, name, ends_on: nil)
    SecureRandom.uuid_v7.tap { @planning.fork_scenario(@plan_id, it, parent_id:, relation: "then", name:, ends_on:) }
  end
end
