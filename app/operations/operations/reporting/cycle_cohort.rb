# frozen_string_literal: true

# Aggregate progress roll-up for an assessment cycle, shared by the web cohort
# view and the MCP server. Scoped to the caller's org subtree (admins/HR see the
# whole cycle). Exposes lifecycle status and timestamps, never rating values:
# the manager chain may see everything about a person, but this is a progress
# report.
#
# Incremental disclosure: defaults to `summary` (funnel + counts + the most
# lagging subtree). Pass `mode: "full"` for the per-participant breakdown.
class Operations::Reporting::CycleCohort < Operations::Base
  include Operations::LifecyclePayload

  DATE_FORMAT = "[0-9]{4}-[0-9]{2}-[0-9]{2}"
  DATE_PATTERN = "^#{DATE_FORMAT}$"
  DATE_KEY = /\A#{DATE_FORMAT}\z/

  description "Aggregate progress for an assessment cycle across the caller's org subtree " \
              "(admins see the whole cycle): the self/manager/aligned funnel, lifecycle status " \
              "counts, at-risk count, the cycle's opened/closed times and the median days from " \
              "enrolment to alignment. In full mode, grouped breakdowns and per-participant " \
              "progress with when each milestone happened (enrolled, self and manager assessment " \
              "complete, alignment started and completed, with who acted) and every role " \
              "alignment, including re-opens. Timestamps are ISO 8601 UTC and record the LATEST " \
              "occurrence: a re-open clears aligned_at until the next completion. The self/manager " \
              "completion stamps update on rating events only, so after a role or framework " \
              "change they can disagree with self_done / manager_done until the next rating. " \
              "aligned_from / aligned_to (full mode only, UTC dates, inclusive) narrow the " \
              "participant list to those with an alignment, against any role, completed in that " \
              "window. A forgotten participant counts in `total` and each group's `total` only: " \
              "the funnel (its `enrolled` included), status counts, at-risk counts, percentages " \
              "and median leave them out, so `total` can exceed `funnel.enrolled`. Each group " \
              "gives its own `enrolled`, and a group of only former members has null aligned_pct " \
              "and at_risk_count. Divide a count from the funnel, status or at-risk figures by " \
              "`enrolled`, never by `total`: `total` is the head count to report alongside. " \
              "Their row has former_member: true, name \"Former member\", empty role_alignments and every " \
              "other field null. Returns no rating values."
  category :read
  approval :none

  parameter :cycle_id, String, required: true,
    schema: Operations::Reporting::CyclesList::CYCLE_ID_SCHEMA
  parameter :mode, String, required: false, allowed: %w[summary full]
  parameter :scope, String, required: false, allowed: %w[mine all]
  parameter :aligned_from, String, required: false, allow_blank: false,
    schema: { pattern: DATE_PATTERN, description: "UTC date, YYYY-MM-DD. Full mode only." }
  parameter :aligned_to, String, required: false, allow_blank: false,
    schema: { pattern: DATE_PATTERN, description: "UTC date, YYYY-MM-DD, inclusive. Full mode only." }

  %i[aligned_from aligned_to].each do |name|
    dependent_required name, requires: :mode
    forbids_when name, if: :mode, equals: "summary"
  end

  def policy_check
    authorize cycle, :cohort?
  end

  def perform
    window = aligned_window
    result = ::Reporting::CycleCohort.new(
      cycle: cycle,
      scope_person_ids: scope_person_ids,
      mode: mode,
      include_role_alignments: mode == :full
    ).call

    serialize(result, window)
  end

  private

  def cycle
    @cycle ||= AssessmentCycle.find_by!(cycle_id: params[:cycle_id])
  end

  def mode
    params[:mode] == "full" ? :full : :summary
  end

  def policy
    @policy ||= AssessmentCyclePolicy.new(context, cycle)
  end

  # nil = whole cycle; otherwise the caller's org subtree. Non-admins are
  # always scoped; admins/HR see the whole cycle unless they pass scope: "mine".
  def scope_person_ids
    return context.person&.all_reports&.pluck(:id) || [] if scope_to_subtree?

    nil
  end

  def scope_to_subtree?
    !policy.cohort_full_access? || params[:scope] == "mine"
  end

  # @return [Range<ActiveSupport::TimeWithZone>, nil]
  def aligned_window
    return nil if params[:aligned_from].blank? && params[:aligned_to].blank?

    from = parse_date(:aligned_from)&.beginning_of_day
    to = parse_date(:aligned_to)&.end_of_day
    raise ParameterError, "aligned_from must not be after aligned_to" if from && to && from > to

    from..to
  end

  def parse_date(name)
    value = params[name]
    return nil if value.blank?
    raise ParameterError, "#{name} must be a date, YYYY-MM-DD" unless DATE_KEY.match?(value)

    Date.iso8601(value).in_time_zone("UTC")
  rescue Date::Error
    raise ParameterError, "#{name} must be a date, YYYY-MM-DD"
  end

  def aligned_in?(participant, window)
    times = [ participant.lifecycle.aligned_at, *participant.role_alignments.map(&:aligned_at) ]
    times.compact.any? { |time| window.cover?(time) }
  end

  def serialize(result, window)
    participants = result.participants
    participants = participants.select { |p| aligned_in?(p, window) } if window

    {
      cycle: {
        id: result.cycle.cycle_id,
        name: result.cycle.name,
        status: result.cycle.status,
        opened_at: lifecycle_time(result.cycle.opened_at),
        planned_end_at: result.cycle.planned_end_at,
        closed_at: lifecycle_time(result.cycle.closed_at)
      },
      total: result.total,
      funnel: funnel_payload(result.funnel),
      status_counts: result.status_counts,
      at_risk_count: result.at_risk_count,
      median_days_to_align: result.median_days_to_align,
      top_lagging_group: group_payload(result.top_lagging_group),
      groups: result.groups.transform_values { |list| list.map { |group| group_payload(group) } },
      participants: participant_payloads(participants)
    }
  end

  def funnel_payload(funnel)
    {
      enrolled: funnel.enrolled,
      self_done: funnel.self_done, self_pct: funnel.self_pct,
      manager_done: funnel.manager_done, manager_pct: funnel.manager_pct,
      aligned: funnel.aligned, aligned_pct: funnel.aligned_pct
    }
  end

  def group_payload(group)
    return nil unless group

    {
      label: group.label,
      total: group.total,
      enrolled: group.funnel.enrolled,
      aligned_pct: (group.funnel.aligned_pct if group.funnel.enrolled.positive?),
      at_risk_count: (group.at_risk_count if group.funnel.enrolled.positive?)
    }
  end

  def participant_payloads(participants)
    rows = participants.flat_map(&:role_alignments)
    actors = person_names(participants.map(&:lifecycle), rows)
    roles = roles_for(rows)
    participants.map { |participant| participant_payload(participant, roles, actors) }
  end

  def participant_payload(participant, roles, actors)
    {
      person_id: participant.person_id,
      name: participant.name,
      role: participant.role_name,
      level_ordinal: participant.level_ordinal,
      status: participant.status,
      self_done: participant.self_done,
      manager_done: participant.manager_done,
      aligned: participant.aligned,
      at_risk: participant.at_risk,
      former_member: participant.former_member,
      **lifecycle_payload(participant.lifecycle, actors),
      last_activity_at: lifecycle_time(participant.last_activity_at),
      role_alignments: participant.role_alignments.map { |row| role_alignment_payload(row, roles, actors) }
    }
  end
end
