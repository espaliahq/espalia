# frozen_string_literal: true

require "test_helper"

class Projections::RegistryTest < ActiveSupport::TestCase
  context "#names" do
    should "list the replayable projections" do
      assert_equal(
        %w[
          frameworks/published_state
          frameworks/suggestion_thread
          person_development/current_assessment
          person_development/evidence_collection
          person_development/evidence_requests
          person_development/comment_thread
          person_development/assessment_authority
          person_development/evidence_suggestions
          assessment_cycles/current_state
          assessment_cycles/calibration_sessions
          org_graph/structure
          org_graph/members
          org_graph/people_columns
          org_graph/fact_ages
          org_graph/unit_activity
          org_graph/leavers
          org_graph/upcoming_leavings
          org_graph/history
          team_planning/plans
          team_planning/plan_members
          team_planning/scenarios
          team_planning/overrides
          team_planning/history
          account_grants/account_flags
          tenant_planning_inputs/tables
          tenant_settings/retention
        ].sort,
        Projections::Registry.names.sort
      )
    end
  end

  context "#fetch" do
    should "resolve a known name to the projection class" do
      assert_equal(
        Frameworks::Projections::PublishedState,
        Projections::Registry.fetch("frameworks/published_state")
      )
    end

    should "raise KeyError on unknown name" do
      assert_raises(KeyError) { Projections::Registry.fetch("does/not/exist") }
    end
  end

  context "registered classes" do
    should "not include sync handlers that dispatch commands" do
      forbidden = [
        AssessmentCycles::SyncHandlers::PersonEnrollmentSync,
        AssessmentCycles::SyncHandlers::AutoEnrollNewAssignments,
        AssessmentCycles::SyncHandlers::FrameworkVersionRollSync,
        AssessmentCycles::SyncHandlers::ParticipantRoleSync,
        AssessmentCycles::SyncHandlers::CalibrationSessionCloseSync,
        AssessmentCycles::SyncHandlers::CalibrationRevisitSync,
        Frameworks::SyncHandlers::FrameworkVersionMigrationSync,
        OrgGraph::SyncHandlers::RetiredUnitMemberships,
        OrgGraph::SyncHandlers::LeaverMemberships,
        PersonDevelopment::SyncHandlers::ForgottenRequesteeSync,
        OrgGraph::SyncHandlers::LeaverMcpAccess,
        OrgGraph::SyncHandlers::PersonDevelopmentFeed,
        OrgGraph::SyncHandlers::UnwrittenLeavingClear,
        FeedbackExchange::AssignmentRetry
      ]
      assert_empty(Projections::Registry.classes & forbidden)
    end

    should "not include async notification handlers" do
      # Replaying these would re-send every historical notification.
      forbidden = [
        PersonDevelopment::AsyncHandlers::EvidenceRequestNotifier,
        PersonDevelopment::AsyncHandlers::CommentNotifier,
        PersonDevelopment::AsyncHandlers::FeedbackNotifier,
        PersonDevelopment::AsyncHandlers::RatingRevisitNotifier,
        PersonDevelopment::AsyncHandlers::LensAlignmentNotifier,
        PersonDevelopment::AsyncHandlers::ExplorationNotifier,
        PersonDevelopment::AsyncHandlers::PlacementSuggester,
        PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggester
      ]
      assert_empty(Projections::Registry.classes & forbidden)
    end
  end
end
