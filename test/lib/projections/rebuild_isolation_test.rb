# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"
require_relative "../../support/two_connection_race"
require_relative "../../support/org_graph_fixture"
require_relative "../../support/rebuild_race"

# Rebuilds one projection as Projections::Replayer.rebuild does, and after its
# reset and each event it applies, reads the projection's rows on another
# connection. That reader must see the rows as they stood before the rebuild,
# which are also the rows it ends with, at every step.
#
# The rows commit here, so the other connection can see them; teardown purges
# the tenant.
class Projections::RebuildIsolationTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include RebuildRace
  include TwoConnectionRace
  include OrgGraphFixture

  self.use_transactional_tests = false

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

    should "refuse a change to a person while it rebuilds, storing nothing" do
      stream = EventStreamNaming.person_stream(@org[:ada].id, tenant: @tenant)
      before = Rails.configuration.event_store.read.stream(stream).count
      outcome = write_during_rebuild(OrgGraph::Projections::History) do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .change_title(@org[:ada].id, "Director", provider: "espalia", effective_on: "2026-06-01")
      end

      assert_kind_of ProjectionVersion::Rebuilding, outcome
      assert_equal before, Rails.configuration.event_store.read.stream(stream).count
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
    TenantPlanningInputs::Projections::Tables ].each { it.prepend(RebuildRace::ObserveEachEvent) }
end
