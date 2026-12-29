# frozen_string_literal: true

# The framework assignments a person reviews, split the way the Assessments
# index (and the MCP assessments_mine tool) present them:
#
# - {#team} — assignments the person actively rates: their direct reports'
#   plus any assignment they hold an active manager-rating delegation for
#   (e.g. a report seconded into their team).
# - {#skip_level} — view-only assignments for everyone deeper in their org
#   subtree (all reports minus direct reports), excluding anything already
#   surfaced in {#team} so an assignment never appears twice.
#
# Single source of truth for both the web controller and the MCP operation.
# The two used to carry near-identical private copies of this logic and
# drifted immediately (delegated skip-level assignments leaked into the MCP
# skip-level list while the web index filed them under Team) — keep any
# future change to this split HERE, not in a caller.
#
# A forgotten person appears in neither list: their record is closed to
# everyone (ForgottenSubjectRefusal).
class Assessments::ReviewableAssignments
  # @param person [Person]
  def initialize(person)
    @person = person
  end

  # @return [ActiveRecord::Relation<PersonFrameworkAssignment>]
  def team
    @team ||= preload(team_ids.empty? ? PersonFrameworkAssignment.none : PersonFrameworkAssignment.where(id: team_ids))
  end

  # @return [Array<String>] the ids of the {#team} assignments
  def team_ids
    @team_ids ||= (direct_report_assignment_ids + delegated_assignment_ids).uniq
  end

  # {#team} and {#skip_level} as one list, oldest assignment first, for a
  # walk that pages both: a delegation granted or revoked mid-walk moves an
  # assignment between the two, never out of this list.
  #
  # @return [ActiveRecord::Relation<PersonFrameworkAssignment>]
  def reviewed
    scope = PersonFrameworkAssignment.where(id: team_ids)
    scope = scope.or(PersonFrameworkAssignment.where(person_id: skip_person_ids)) if skip_person_ids.any?
    preload(scope.order(:created_at, :id))
  end

  # Deterministically ordered (oldest assignment first; id tiebreak — the PK
  # is a deterministic UUIDv5, so it is stable but not time-ordered) so
  # offset pagination is stable.
  #
  # @return [ActiveRecord::Relation<PersonFrameworkAssignment>]
  def skip_level
    @skip_level ||= begin
      scope =
        if skip_person_ids.empty?
          PersonFrameworkAssignment.none
        else
          rel = PersonFrameworkAssignment.where(person_id: skip_person_ids)
          team_ids.any? ? rel.where.not(id: team_ids) : rel
        end
      preload(scope.order(:created_at, :id))
    end
  end

  # Of the given assignments, those whose open explorations the person reads:
  # everyone's below them in the line, and any they hold a delegation for.
  #
  # @param assignments [Array<PersonFrameworkAssignment>]
  # @return [Array<PersonFrameworkAssignment>]
  def exploring(assignments)
    delegated = delegated_assignment_ids.to_set
    assignments.select { |a| line_ids.include?(a.person_id) || delegated.include?(a.id) }
  end

  private

  def line_ids
    @line_ids ||= @person.line_below.pluck(:id).to_set
  end

  def preload(scope)
    scope.includes(:framework, :role, :level)
  end

  def skip_person_ids
    @skip_person_ids ||= @person.all_reports.remembered.pluck(:id) - direct_report_person_ids
  end

  def direct_report_person_ids
    @direct_report_person_ids ||= @person.direct_reports.remembered.pluck(:id)
  end

  def direct_report_assignment_ids
    return [] if direct_report_person_ids.empty?

    PersonFrameworkAssignment.where(person_id: direct_report_person_ids).ids
  end

  # Assignment ids the person holds an active manager-rating delegation for.
  def delegated_assignment_ids
    @delegated_assignment_ids ||= find_delegated_assignment_ids
  end

  def find_delegated_assignment_ids
    pairs = ManagerAssessmentDelegation.active.for_delegate(@person.id)
      .where.not(person_id: Person.forgotten.select(:id))
      .pluck(:person_id, :framework_id)
    return [] if pairs.empty?

    pairs.map { |pid, fid| PersonFrameworkAssignment.where(person_id: pid, framework_id: fid) }
         .reduce(:or).ids
  end
end
