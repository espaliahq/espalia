# frozen_string_literal: true

# Lists the caller's own framework assignments plus the assignments they
# review — the data behind the web Assessments index, split the same way
# via {Assessments::ReviewableAssignments}: `direct_reports:` is the Team
# list (direct reports + assignments the caller holds an active
# manager-rating delegation for), `skip_level_reports:` is the view-only
# rest of their org subtree. Read-only; scoped by acts_as_tenant and
# AssessmentPolicy#index? (`person.present?`).
#
# Returns a single hash with `own:`, `direct_reports:`, and
# `skip_level_reports:` arrays so an MCP client can present them as
# separate lists without re-grouping, plus `explorations:` — the open
# declared explorations (ADR-22) on the caller's own assessments, and on
# those of everyone below them in the line, never a cohort's. The two
# report lists page together with `limit:` and `cursor:`, as a manager
# high in a large organisation has a long line; `next_cursor:` names the
# next page, and `explorations.team` follows the page. Each row includes enough identity,
# framework, and open-cycle context to pick the next drill-in
# (assessments_get) without an extra round trip.
class Operations::Assessments::Mine < Operations::Base
  include Operations::Assessments::ExplorationPayload

  # Team rows a page holds when the caller names no limit, and at most.
  DEFAULT_LIMIT = 100
  MAX_LIMIT = 200

  # @return [Integer] team rows a page holds by default; a seam for tests
  def self.default_limit = DEFAULT_LIMIT

  description "List the caller's own assessment assignments plus the ones they review: their team's (direct reports and active rating delegations) and, view-only, their skip-level reports' assignments. explorations lists the open explorations of other roles on the caller's own assessments and, read only, on those of everyone below them in the line. " \
              "direct_reports and skip_level_reports page together, direct reports first, oldest assignment first: limit rows a page (default #{DEFAULT_LIMIT}, at most #{MAX_LIMIT}). " \
              "Pass next_cursor back as cursor for the next page; it is null on the last. explorations.team covers the page's rows; own and explorations.own are always whole."
  category :read
  approval :none

  parameter :limit, Integer, required: false
  parameter :cursor, String, required: false

  def policy_check
    raise Pundit::NotAuthorizedError, "not linked to a person" if context.person.nil?

    authorize PersonFrameworkAssignment, :index?
  end

  # @return [Hash{Symbol=>Array<Hash>}] three-key payload:
  #   - `:own` — assignments where the caller is the assessee. Each row has
  #     `:id, :framework{id,name,current_published_version}, :role{id,code,name},
  #     :level{id,ordinal,title}, :current_cycle{id,name,status,planned_end_at}|nil`.
  #   - `:direct_reports` — same shape, plus `:assessee{id,name,email}` for
  #     the person being assessed. Includes assignments the caller holds an
  #     active manager-rating delegation for, mirroring the web Team section.
  #   - `:skip_level_reports` — same shape as `:direct_reports`, for people
  #     deeper in the caller's org subtree (viewable, not ratable).
  #   - `:explorations` — `{ own:, team: }`, each an array of open
  #     explorations ({ExplorationPayload}) with `:assignment_id`; `team:`
  #     covers everyone below the caller in the line and delegated
  #     assignments, each also with `:assessee{id,name,email}`.
  #   - `:next_cursor` — the cursor for the next page of team rows, nil on the last.
  def perform
    own = PersonFrameworkAssignment.for_person(context.person.id)
      .includes(:framework, :role, :level).to_a
    reviewable = Assessments::ReviewableAssignments.new(context.person)
    rows, next_cursor = team_page(reviewable)
    reports = rows.filter_map { |section, a| a if section == "direct" }
    skip_levels = rows.filter_map { |section, a| a if section == "skip_level" }
    open_cycles = AssessmentCycle.open_cycles_for(cycle_keys(own + reports + skip_levels))
    people_by_id = Person.where(id: (reports + skip_levels).map(&:person_id)).index_by(&:id)

    {
      own: own.map { |a| serialize(a, open_cycles) },
      direct_reports: reports.map { |a| serialize(a, open_cycles, assessee: people_by_id[a.person_id]) },
      skip_level_reports: skip_levels.map { |a| serialize(a, open_cycles, assessee: people_by_id[a.person_id]) },
      explorations: {
        own: open_explorations(own),
        team: open_explorations(reviewable.exploring(reports + skip_levels), people_by_id: people_by_id)
      },
      next_cursor: next_cursor
    }
  end

  private

  # One page of the walk through direct_reports then skip_level_reports.
  # Each page queries the caller's line afresh; the cursor only says where
  # to start.
  #
  # @return [Array(Array<Array(String, PersonFrameworkAssignment)>, String)] the page's rows and the next cursor
  def team_page(reviewable)
    position = Operations::KeysetCursor.decode(params[:cursor], sections: { "direct" => 2, "skip_level" => 2 })
    size = limit
    rows = []
    rows.concat(walk(reviewable.team.reorder(:created_at, :id), "direct", position&.key, size + 1)) if position.nil? || position.section == "direct"
    if rows.size <= size
      after = position&.key if position&.section == "skip_level"
      rows.concat(walk(reviewable.skip_level, "skip_level", after, size + 1 - rows.size))
    end

    page = rows.first(size)
    return [ page, nil ] unless rows.size > size

    section, last = page.last
    [ page, Operations::KeysetCursor.encode(section, [ Operations::KeysetCursor.time_key(last.created_at), last.id ]) ]
  end

  def walk(scope, section, after, take)
    return [] if take <= 0

    if after
      at = Operations::KeysetCursor.parse_time(after.first)
      scope = scope.where("(person_framework_assignments.created_at, person_framework_assignments.id) > (?, ?)", at, after.last)
    end
    scope.limit(take).map { [ section, it ] }
  end

  def limit
    requested = params[:limit].to_i
    requested.positive? ? [ requested, MAX_LIMIT ].min : self.class.default_limit
  end

  # @param assignments [Array<PersonFrameworkAssignment>]
  # @param people_by_id [Hash{String => Person}, nil] to name the assessee
  # @return [Array<Hash>]
  def open_explorations(assignments, people_by_id: nil)
    return [] if assignments.empty?

    by_key = assignments.index_by { |a| [ a.person_id, a.framework_id ] }
    AssessmentExploration.open
      .where(person_id: assignments.map(&:person_id).uniq, framework_id: assignments.map(&:framework_id).uniq)
      .includes(:target_role, :started_by, :closed_by).order(:started_at)
      .filter_map do |exploration|
        assignment = by_key[[ exploration.person_id, exploration.framework_id ]]
        next unless assignment

        row = { assignment_id: assignment.id, **exploration_payload(exploration) }
        assessee = people_by_id && people_by_id[assignment.person_id]
        row[:assessee] = person_payload(assessee) if assessee
        row
      end
  end

  def cycle_keys(assignments)
    assignments.map { |a| [ a.framework_id, a.person_id ] }
  end

  def serialize(assignment, open_cycles, assessee: nil)
    row = {
      id: assignment.id,
      framework: framework_payload(assignment.framework),
      role: role_payload(assignment.role),
      level: level_payload(assignment.level),
      current_cycle: cycle_payload(open_cycles[[ assignment.framework_id, assignment.person_id ]])
    }
    row[:assessee] = person_payload(assessee) if assessee
    row
  end

  def framework_payload(framework)
    return nil unless framework

    { id: framework.framework_id, name: framework.name,
      current_published_version: framework.current_published_version }
  end

  def role_payload(role)
    role && { id: role.role_id, code: role.code, name: role.name }
  end

  def level_payload(level)
    level && { id: level.level_id, ordinal: level.ordinal, title: level.title }
  end

  def cycle_payload(cycle)
    return nil unless cycle

    {
      id: cycle.cycle_id,
      name: cycle.name,
      status: cycle.status,
      planned_end_at: cycle.planned_end_at&.iso8601
    }
  end

  def person_payload(person)
    { id: person.id, name: person.name, email: person.email }
  end
end
