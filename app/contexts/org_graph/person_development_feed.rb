# frozen_string_literal: true

# Brings one person's Person Development stream into line with what their
# Org Graph stream holds today: the role and level their title and level
# map to, their reporting manager, and whether they still work here.
#
# It reads both streams and issues only the commands that close the gap, so
# running it twice does nothing the second time. With `apply: false` it
# reports the same changes without issuing them.
#
# Only HRIS-held people are placed: someone Espalia holds keeps the
# assignment people gave them until they are inactive, when
# {#offboard_espalia_held} withdraws them. A leaver is withdrawn and
# unassigned whether or not they have since been forgotten; a forgotten
# person gets nothing more. An unmapped title keeps the assignment they have.
#
# Placement reads the framework the title mapping resolves into. The
# reporting manager is recorded in every framework the person is assigned
# in, for HRIS-held and Espalia-held people alike, and is cleared only when
# whoever supplies the fact recorded that they have none.
#
# @example
#   OrgGraph::PersonDevelopmentFeed.new(tenant).reconcile(person_id) # => [:change_level]
class OrgGraph::PersonDevelopmentFeed
  # What {#reconcile} can do to a person, in the order it does them.
  KINDS = %i[withdraw unassign assign change_role change_level record_manager clear_manager].freeze

  # The reason a leaver's withdrawal and unassignment carry, as the sync's.
  OFFBOARD_REASON = "left_company"

  # The projections a reconcile plans from: assignments, open enrollments,
  # and the framework the title mapping resolves into.
  PLANNED_FROM = [
    PersonDevelopment::Projections::CurrentAssessment::PROJECTION_NAME,
    AssessmentCycles::Projections::CurrentState::PROJECTION_NAME,
    Frameworks::Projections::PublishedState::PROJECTION_NAME
  ].freeze

  # @param tenant [Tenant]
  # @param apply [Boolean] issue the commands; false only reports them
  # @param planned [Hash{String => Array}, nil] collects each person's assignment,
  #   role, level and manager changes with the ids they write, or would write
  # @param org_graph [OrgGraph::Repository]
  # @param person_development [PersonDevelopment::CommandHandler]
  # @param cycles [AssessmentCycles::CommandHandler]
  def initialize(tenant, apply: true, planned: nil, org_graph: OrgGraph::Repository.new,
                 person_development: PersonDevelopment::CommandHandler.new,
                 cycles: AssessmentCycles::CommandHandler.new)
    @tenant = tenant
    @apply = apply
    @planned = planned
    @org_graph = org_graph
    @person_development = person_development
    @cycles = cycles
  end

  # @param person_id [String]
  # @return [Array<Symbol>] the changes made, or that would be made, from {KINDS}
  # @raise [ProjectionVersion::Rebuilding] while a projection in {PLANNED_FROM} rebuilds
  def reconcile(person_id)
    ProjectionVersion.unless_rebuilding(*PLANNED_FROM) { reconcile_unguarded(person_id) }
  end

  # Withdraws and unassigns an inactive person Espalia holds, with the
  # commands the sync's own offboarding issues, so someone forgotten
  # offboards the same way. Anyone else is left to {#reconcile}.
  #
  # @param person_id [String]
  # @return [Array<Symbol>] a :withdraw or :unassign for each change made, or that would be made
  # @raise [ProjectionVersion::Rebuilding] while a projection in {PLANNED_FROM} rebuilds
  def offboard_espalia_held(person_id)
    ProjectionVersion.unless_rebuilding(*PLANNED_FROM) do
      next [] unless Person.inactive.exists?(id: person_id, hris_source: nil)

      cycle_ids, framework_ids = participation(person_id)
      cycle_ids.each { |cycle_id| issue { @cycles.unenroll(cycle_id, person_id, OFFBOARD_REASON) } }
      framework_ids.each { |id| issue { @person_development.offboard_from_framework(person_id, id) } }
      ([ :withdraw ] * cycle_ids.size) + ([ :unassign ] * framework_ids.size)
    end
  end

  private

  def reconcile_unguarded(person_id)
    person = Person.find_by(id: person_id)
    return [] if person.nil?

    stream = @org_graph.load_person(person_id)
    return [] unless stream.recorded?
    return espalia_held(person, stream) if person.hris_source.nil?
    return offboard(person_id) if stream.left?
    return [] if stream.forgotten?

    placed = framework ? place(person_id, stream, @person_development.load(person_id, framework_id)) : []
    placed + managers(person, stream, also: placed.include?(:assign) ? framework_id : nil)
  end

  # A leaver keeps the manager on record, as an HRIS-held leaver does, and
  # {#offboard_espalia_held} withdraws them.
  def espalia_held(person, stream)
    return [] if person.forgotten? || stream.forgotten? || stream.left?

    managers(person, stream)
  end

  # Every open cycle and every framework, as the sync's own sweep did, not
  # only the framework the title mapping assigns into.
  def offboard(person_id)
    cycle_ids, framework_ids = participation(person_id)
    cycle_ids.each { |cycle_id| issue { @cycles.unenroll(cycle_id, person_id, OFFBOARD_REASON) } }
    framework_ids.each { |id| issue { @person_development.offboard_from_framework(person_id, id) } }
    ([ :withdraw ] * cycle_ids.size) + ([ :unassign ] * framework_ids.size)
  end

  # @return [Array(Array<String>, Array<String>)] the open cycles they are enrolled in, and their frameworks
  def participation(person_id)
    [ AssessmentCycleEnrollment.active.where(person_id:).joins(:cycle).where(assessment_cycles: { status: "open" }).pluck(:cycle_id),
      PersonFrameworkAssignment.where(person_id:).pluck(:framework_id) ]
  end

  def place(person_id, stream, held)
    target = resolution.target(stream.fact(:title), OrgGraph::LevelLabel.ordinal(stream.fact(:level)))
    return [] unless target.status == :resolved

    role_id = target.role.role_id
    level_id = target.level.level_id
    if !held.assigned?
      issue { @person_development.assign_to_framework(person_id, framework_id, role_id, level_id) }
      planned(person_id, :assign, framework_id:, role_id:, level_id:)
    elsif held.role_id != role_id
      issue { @person_development.change_person_role(person_id, framework_id, role_id, level_id) }
      planned(person_id, :change_role, framework_id:, role_id:, level_id:)
    elsif held.level_id != level_id
      issue { @person_development.change_person_level(person_id, framework_id, level_id) }
      planned(person_id, :change_level, framework_id:, level_id:)
    else
      []
    end
  end

  # Runs after placement, so someone assigned just now gets their manager in
  # the same pass: `also` names that framework while the assignment it
  # writes is still on its way, or never written in a preview.
  def managers(person, stream, also: nil)
    framework_ids = (PersonFrameworkAssignment.where(person_id: person.id).order(:framework_id).pluck(:framework_id) + [ also ]).compact.uniq
    framework_ids.flat_map do |id|
      held = @person_development.load(person.id, id)
      next [] unless held.assigned? || id == also

      manager(person, stream, held, id)
    end
  end

  def manager(person, stream, held, framework_id)
    manager_id = stream.fact(:manager_id)
    source = person.hris_source && stream.fact_supplier(:manager_id) == person.hris_source ? "hris" : "org_graph"
    if manager_id.present?
      return [] if manager_id == held.manager_id

      issue { @person_development.record_reporting_manager(person.id, framework_id, manager_id, source:) }
      planned(person.id, :record_manager, framework_id:, manager_id:)
    elsif held.manager_id && stream.fact_supplier(:manager_id).present?
      issue { @person_development.clear_reporting_manager(person.id, framework_id, source:) }
      [ :clear_manager ]
    else
      []
    end
  end

  def issue
    yield if @apply
  end

  # @return [Array<Symbol>] the kind, as {#reconcile} reports it
  def planned(person_id, kind, **ids)
    (@planned[person_id] ||= []) << [ kind, ids ] if @planned
    [ kind ]
  end

  def resolution
    @resolution ||= Integrations::HrisTitleResolution.new(@tenant)
  end

  def framework = resolution.framework

  def framework_id = framework.framework_id
end
