# frozen_string_literal: true

# Flags a capability × level expectation as unclear from a live calibration
# session — the room's "this text is the problem" outcome.
#
# The flag raises a framework **clarification** (a non-proposal suggestion —
# see docs/architecture/calibration-sessions.md → "The clarification kind")
# with an auto-composed rationale carrying the session context, then records
# `CalibrationExpectationFlagged` on the session stream with the resulting
# suggestion_id so the follow-through page can track the discussion's status.
# Two streams, deliberately not atomic — the framework write leads (a
# clarification without session provenance is still a valid clarification;
# a provenance record pointing at nothing is not).
#
# Authorized as the session facilitator (or tenant admin) — deliberately
# independent of framework collaborator roles: the flag is raised on the
# session's authority.
class Operations::CalibrationSessions::FlagExpectation < Operations::Base
  include Operations::CalibrationSessions::ScopeChecks
  include Operations::CapabilityGuard

  description "Flag a capability × level expectation as unclear from a live calibration session — raises a framework clarification."
  category :write
  approval :mcp_client

  parameter :session_id, String, required: true
  parameter :capability_stable_id, String, required: true
  parameter :level_ordinal, Integer, required: true
  # The room's note on what is unclear (folded into the clarification's
  # rationale after the session-context prefix).
  parameter :reason, String

  def policy_check
    authorize session, :flag_expectation?
  end

  # @return [Hash] `{ session_id, suggestion_id, capability_stable_id, level_ordinal, target_entity_type }`
  def perform
    ensure_uuid!(:capability_stable_id, params[:capability_stable_id])
    ensure_session_started!
    require_author!
    ensure_active_capability!(session.framework_id, params[:capability_stable_id])
    ensure_cell_unflagged!
    ensure_level_exists!

    suggestion_id = SecureRandom.uuid_v7
    begin
      Frameworks::CommandHandler.new.request_clarification(
        session.framework_id, suggestion_id, anchor_type, anchor_id,
        author_id: context.person&.id&.to_s,
        level_ordinal: params[:level_ordinal],
        rationale: composed_rationale
      )

      command_handler.flag_expectation(
        session.id,
        capability_stable_id: params[:capability_stable_id],
        level_ordinal: params[:level_ordinal],
        suggestion_id: suggestion_id,
        flagged_by_id: context.person&.id,
        reason: params[:reason].presence
      )
    rescue DomainRefusal => e
      # Aggregate refusals (a concurrent flag winning the pre-check race,
      # session lifecycle changes mid-request) are client-state problems —
      # classify as invalid params (-32602 / flash), never a 500/-32603.
      raise Operations::Base::ParameterError, e.message
    end

    {
      session_id: session.id,
      suggestion_id: suggestion_id,
      capability_stable_id: params[:capability_stable_id],
      level_ordinal: params[:level_ordinal],
      target_entity_type: anchor_type
    }
  end

  private

  def ensure_session_started!
    return if session.started?

    raise Operations::Base::ParameterError,
          "session is #{session.status} — expectations are flagged from a live session"
  end

  # The clarification's author is a first-class domain fact
  # (framework_suggested_edits.author_id is NOT NULL), and
  # flag_expectation? admits a tenant admin with no linked Person — guard
  # here so that account gets a clean invalid-params error instead of a
  # projection-level RecordInvalid (a 500 / MCP -32603).
  def require_author!
    return if context.person.present?

    raise Operations::Base::ParameterError,
          "Flagging an expectation requires a linked person; this account has none."
  end

  # The flagged level must exist in the session's framework — a typo'd
  # ordinal would otherwise mint a capability-anchored clarification for a
  # level nobody can ever render or resolve against. A cell with an
  # expectation at this ordinal proves the level by construction.
  def ensure_level_exists!
    return if expectation

    ordinals = FrameworkState::Level
      .joins(role: :role_family)
      .where(framework_role_families: { framework_id: session.framework_id })
      .distinct.pluck(:ordinal)
    return if ordinals.include?(params[:level_ordinal])

    raise Operations::Base::ParameterError,
          "level_ordinal #{params[:level_ordinal]} does not exist in this framework"
  end

  # One flag per cell per session (the aggregate re-checks serialized against
  # the stream; this is the friendly pre-check).
  def ensure_cell_unflagged!
    already = CalibrationSessions::SessionOutcomes.new(session: session).flags
      .any? do |f|
        f[:capability_stable_id] == params[:capability_stable_id] &&
          f[:level_ordinal] == params[:level_ordinal] &&
          # An EXAMPLE flag on this cell is a different outcome — it must
          # not block the expectation flag (the aggregate keys on the
          # illustration too; the pre-check has to match its invariant).
          f[:illustration_id].nil?
      end
    return unless already

    raise Operations::Base::ParameterError,
          "this cell was already flagged in this session — the discussion lives on the framework clarification"
  end

  # "Flagged during «name» calibration" + the room's note when given — the
  # clarification's question, readable on the framework side without any
  # calibration context.
  def composed_rationale
    prefix = "Flagged during #{session.name} calibration"
    reason = params[:reason].to_s.strip
    reason.present? ? "#{prefix}: #{reason}" : "#{prefix} — raters read this expectation inconsistently."
  end

  def anchor_type
    expectation ? "behavioural_expectation" : "capability"
  end

  def anchor_id
    expectation ? expectation.expectation_id : capability.capability_id
  end

  # The cell's expectation in the session's framework, if defined. Calibration
  # rates the published version, so the read model is the right source.
  def expectation
    return @expectation if defined?(@expectation)

    @expectation = FrameworkState::BehaviouralExpectation.find_by(
      capability_id: capability.capability_id, level_ordinal: params[:level_ordinal]
    )
  end

  def capability
    @capability ||= FrameworkState::Capability
      .joins(:category)
      .where(framework_capability_categories: { framework_id: session.framework_id })
      .find_by!(stable_id: params[:capability_stable_id])
  end
end
