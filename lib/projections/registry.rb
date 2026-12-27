# frozen_string_literal: true

# Single source of truth for replayable projections.
#
# Listed classes MUST implement the projection rebuild contract — see
# [docs/guidelines/event-sourcing.md](docs/guidelines/event-sourcing.md):
#   * constant `PROJECTION_NAME` — stable identifier used in `projection_versions.name`
#   * constant `CODE_VERSION` — bumped when handler logic or `reset!` semantics change
#   * `.handled_events` — Array<Class> of event classes (also the live-subscription set)
#   * `.reset!(tenant:)` — idempotent truncation of every read model the projection writes,
#     scoped to one tenant
#     (`org_graph/people_columns` instead writes each person's end state there, and its
#     replay writes nothing)
#
# Sync cross-stream handlers that DISPATCH commands
# (`AssessmentCycles::SyncHandlers::PersonEnrollmentSync`,
# `AssessmentCycles::SyncHandlers::AutoEnrollNewAssignments`) are deliberately
# excluded — replaying them would re-fire side effects against already-applied
# state.
#
module Projections::Registry
  # Each registered projection owns its read-model tables exclusively
  # (see `docs/guidelines/event-sourcing.md`). Order here is conventional;
  # iteration order is no longer load-bearing for rebuild correctness.
  REPLAYABLE = {
    "frameworks/published_state"             => "Frameworks::Projections::PublishedState",
    "frameworks/suggestion_thread"           => "Frameworks::Projections::SuggestionThread",
    "assessment_cycles/current_state"        => "AssessmentCycles::Projections::CurrentState",
    "assessment_cycles/calibration_sessions" => "AssessmentCycles::Projections::CalibrationSessions",
    "person_development/current_assessment"  => "PersonDevelopment::Projections::CurrentAssessment",
    "person_development/evidence_collection" => "PersonDevelopment::Projections::EvidenceCollection",
    "person_development/evidence_requests"   => "PersonDevelopment::Projections::EvidenceRequests",
    "person_development/comment_thread"      => "PersonDevelopment::Projections::CommentThread",
    "person_development/assessment_authority" => "PersonDevelopment::Projections::AssessmentAuthority",
    "person_development/evidence_suggestions" => "PersonDevelopment::Projections::EvidenceSuggestions",
    "org_graph/structure"                    => "OrgGraph::Projections::Structure",
    "org_graph/members"                      => "OrgGraph::Projections::Members",
    "org_graph/people_columns"               => "OrgGraph::Projections::PeopleColumns",
    "org_graph/fact_ages"                    => "OrgGraph::Projections::FactAges",
    "org_graph/unit_activity"                => "OrgGraph::Projections::UnitActivity",
    "org_graph/leavers"                      => "OrgGraph::Projections::Leavers",
    "org_graph/upcoming_leavings"                => "OrgGraph::Projections::UpcomingLeavings",
    "org_graph/history"                      => "OrgGraph::Projections::History",
    "team_planning/plans"                    => "TeamPlanning::Projections::Plans",
    "team_planning/plan_members"             => "TeamPlanning::Projections::PlanMembers",
    "team_planning/scenarios"                => "TeamPlanning::Projections::Scenarios",
    "team_planning/overrides"                => "TeamPlanning::Projections::Overrides",
    "team_planning/history"                  => "TeamPlanning::Projections::History",
    "account_grants/account_flags"           => "AccountGrants::Projections::AccountFlags",
    "tenant_settings/retention"              => "TenantSettings::Projections::Retention",
    "tenant_planning_inputs/tables"          => "TenantPlanningInputs::Projections::Tables"
  }.freeze

  # @return [Array<String>] the registered projection names
  def self.names
    REPLAYABLE.keys
  end

  # @param name [String] a registered projection name
  # @return [Class] the projection class
  # @raise [KeyError] if not registered
  def self.fetch(name)
    REPLAYABLE.fetch(name) do
      raise KeyError, "Unknown projection: #{name.inspect}. Known: #{names.inspect}"
    end.constantize
  end

  # @return [Array<Class>] every registered projection class, resolved
  def self.classes
    REPLAYABLE.values.map(&:constantize)
  end
end
