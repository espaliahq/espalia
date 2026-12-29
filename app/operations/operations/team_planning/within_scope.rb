# frozen_string_literal: true

# What keeps a scoped plan's changes about the people, units and positions it
# covers, for the writes that set a change and for an undo or redo, which can
# restore one ([#365](https://github.com/espaliahq/espalia/issues/365)).
# A write that leaves someone from outside placed only in retired units is refused, however it was made.
module Operations::TeamPlanning::WithinScope
  PLACING = { ::TeamPlanning::Events::UnitSet => "unit", ::TeamPlanning::Events::PositionSet => "position" }.freeze
  RETIRED_SEAT = "This unit is retired in this scenario. Bring it back before moving a seat into it."
  OUTSIDE_PERSON = "This person is outside the units this plan covers. Place them in one of its units first."
  PLACING_FACETS = [ ::TeamPlanning::Events::AssignmentSet.facet, ::TeamPlanning::Events::PositionSet.facet ].freeze

  private

  # A scoped plan holds changes about the people it covers, and about someone
  # outside only through the change that places them in a covered unit
  # ([#338](https://github.com/espaliahq/espalia/issues/338)). The refusal
  # says nothing about the person the plan can't show.
  def within_scope!(plan, kind, subject_id, end_state, scenario_id: scenario_id!(:scenario_id))
    record = TeamPlanningPlan.find(plan.plan_id)
    return if record.scope_unit_ids.blank?

    resolution = ::TeamPlanning::Resolution.new(context:, plan: record, scenario_id:)
    map, winning = resolution.resolved(plan)
    place_within_scope!(map, kind, subject_id, end_state, closed_units: resolution.closed_position_units(plan, winning))
    lines_within_scope!(plan, map, scenario_id, kind, subject_id, end_state)
    return unless map.outside_ids.include?(subject_id)
    return if kind == ::TeamPlanning::Events::AssignmentSet && brings_in?(map, end_state)

    raise Operations::Base::ParameterError, OUTSIDE_PERSON
  end

  # The retired-unit rule, judged on the placement the write leaves. Retiring
  # a unit someone already holds is not such a write, so they stay, and
  # {Attention} flags them.
  #
  # @param plan [TeamPlanning::PlanAggregate] with the write applied, not yet stored
  # @param scenario_id [String]
  # @param subject_id [String] whom or what the write is about
  # @param facet [String] the facet the write sets, clears or restores
  # @raise [Operations::Base::ParameterError] for a write the rule refuses
  def none_in_through_retired!(plan, scenario_id, subject_id, facet)
    return unless PLACING_FACETS.include?(facet)

    after = in_through_retired(plan, scenario_id) or return
    before = in_through_retired(::TeamPlanning::Repository.new.load_plan(plan.plan_id), scenario_id)
    return if after.subset?(before) && !after.include?(subject_id)

    raise Operations::Base::ParameterError, OUTSIDE_PERSON
  end

  # @return [Set<String>, nil] who from outside the plan is placed only in retired units; nil for a plan with no scope
  def in_through_retired(plan, scenario_id)
    record = TeamPlanningPlan.find(plan.plan_id)
    return if record.scope_unit_ids.blank?

    resolution = ::TeamPlanning::Resolution.new(context:, plan: record, scenario_id:)
    map, = resolution.resolved(plan)
    from_outside = resolution.outside_at_base_ids
    retired = map.retired_units.to_set(&:id)
    live = map.units.to_set(&:id)
    map.people.select do |person|
      from_outside.include?(person.id) && person.memberships.any? { retired.include?(it.unit_id) } && person.memberships.none? { live.include?(it.unit_id) }
    end.to_set(&:id)
  end

  # A unit or position the plan doesn't cover takes a change only from the one
  # that places it under a covered unit, and no change may place one outside.
  # A closed position is off the map, so its unit comes from `closed_units`.
  def place_within_scope!(map, kind, subject_id, end_state, closed_units: {})
    raise Operations::Base::ParameterError, RETIRED_SEAT if moves_into_retired?(map, kind, subject_id, end_state, closed_units)

    if (noun = PLACING[kind])
      return if lands_inside?(map, kind, subject_id, end_state)
    elsif map.cut_ids.include?(subject_id)
      noun = map.cut_unit_ids.include?(subject_id) ? "unit" : "position"
    elsif closed_units.key?(subject_id) && !map.known_unit_ids.include?(closed_units[subject_id])
      noun = "position"
    elsif kind == ::TeamPlanning::Events::UnitSuccessionSet && !kind.refers_to(end_state.to_h.symbolize_keys).all? { map.known_unit_ids.include?(it) }
      noun = "unit"
    else
      return
    end
    raise Operations::Base::ParameterError, "This #{noun} is outside the units this plan covers. Place it in one of its units first."
  end

  # A scoped plan holds only the budget lines its seats can draw on
  # ([#378](https://github.com/espaliahq/espalia/issues/378)), so no change
  # may name, add or draw on one outside them. A line outside reads as one that
  # doesn't exist; only a cost centre the caller gave is refused as outside.
  def lines_within_scope!(plan, map, scenario_id, kind, subject_id, end_state)
    end_state = end_state.to_h.symbolize_keys
    ids = if kind.in?([ ::TeamPlanning::Events::BudgetLineSet, ::TeamPlanning::Events::BudgetLineCut ]) then [ subject_id ]
    elsif kind == ::TeamPlanning::Events::PositionFundingSet then Array(end_state[:draws]).map { it.to_h.symbolize_keys[:budget_line_id] }
    else return
    end
    if ids.any? { line_outside?(plan, map, scenario_id, it) }
      raise Operations::Base::ParameterError, Operations::TeamPlanning::BudgetLineWrite::NO_SUCH_LINE
    end
    return unless kind == ::TeamPlanning::Events::BudgetLineSet && !map.holds_cost_centre?(end_state[:cost_centre])

    raise Operations::Base::ParameterError, "This budget line is outside the cost centres this plan covers. Widen the plan's units first."
  end

  # A line is judged by the cost centre the scenario last gave it, even after a
  # cut, so a later edit to the organisation's line never changes what the plan
  # holds. A line the scenario never set is judged as the map holds it.
  def line_outside?(plan, map, scenario_id, line_id)
    set = plan.resolution_chain(scenario_id).flat_map { plan.changes_in(it) }
              .reverse.find { it.is_a?(::TeamPlanning::Events::BudgetLineSet) && it.data[:subject_id] == line_id }
    return !map.holds_cost_centre?(set.data[:cost_centre]) if set
    return map.outside_line?(line_id) if map.line?(line_id)

    !map.holds_cost_centre?(TenantPlanningInputs::Projections::Tables.unless_rebuilding { ::BudgetLine.find_by(id: line_id)&.cost_centre })
  end

  # A retired unit takes no seat moved in or reopened there, as it takes no new
  # people. A seat already there can still change.
  def moves_into_retired?(map, kind, subject_id, end_state, closed_units)
    return false unless kind == ::TeamPlanning::Events::PositionSet

    unit_id = end_state.to_h.symbolize_keys[:unit_id]
    unit_of = map.position_units.merge(closed_units)
    unit_of.key?(subject_id) && unit_of[subject_id] != unit_id && map.retired_units.any? { it.id == unit_id }
  end

  def lands_inside?(map, kind, subject_id, end_state)
    return true if kind == ::TeamPlanning::Events::UnitSet && map.scope_ids.include?(subject_id)

    kind.refers_to(end_state.to_h.symbolize_keys).any? { map.known_unit_ids.include?(it) }
  end

  # A seat brings someone in only through a live unit the plan covers: a
  # retired one takes no new people. The scope cut keeps a seat with no unit,
  # though no write makes one today.
  def brings_in?(map, end_state)
    unit_of = map.position_units
    units = map.units.to_set(&:id)
    Array(end_state[:placements]).any? do |placement|
      placement = placement.to_h.symbolize_keys
      units.include?(placement[:unit_id]) || units.include?(unit_of[placement[:position_id]])
    end
  end
end
