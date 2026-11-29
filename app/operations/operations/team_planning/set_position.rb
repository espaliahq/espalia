# frozen_string_literal: true

# Opens a position in a scenario, or changes or reopens one, as a
# PositionSet change. The role, level and position checks run under the
# plan's lock, after the editor check, so an outsider gets "No such plan"
# and learns nothing about the framework
# [#228](https://github.com/espaliahq/espalia/issues/228).
class Operations::TeamPlanning::SetPosition < Operations::Base
  include Operations::TeamPlanning::ChangeWrite

  POSITION = ::TeamPlanning::Events::PositionSet

  description "Open a position in a scenario of a Team Planning plan, or change or reopen one by passing its " \
              "position_id. A position is a framework role and one of that role's levels (the level pay bands " \
              "key on), in a unit, at an FTE above 0 and at most 1. basis 'backfill' is committed budget; 'new' " \
              "is planned. cost_centre is the position's own label, which decides its open seat and any occupant the plan " \
              "changes, ahead of the cost_centre rules; an occupant the plan leaves alone keeps their own. Omit it to leave " \
              "the position to the rules, which clears any label it had. hiring_status is not_started (the default), recruiting, " \
              "on_hold (recruiting paused: the seat is empty and gets no forecast start) or offer_accepted, which needs a " \
              "target_start. target_start is the date the seat is filled from. An open seat needs one, though a backfill, or a seat " \
              "someone leaves in this step, can wait, as the leaver's leaving date sets the day. A seat " \
              "left undated from before this rule counts from the day it opened, is forecast to start the unit's " \
              "time_to_hire rule after that, and, unless it is a backfill or a seat someone leaves in this step, needs a target_start at its next edit. Give every field each time: the scenario's position becomes exactly this. Steps after " \
              "the scenario, and its alternatives, inherit it unless they change it. Refused unless the caller " \
              "is one of the plan's editors."
  category :write
  approval :mcp_client

  parameter :plan_id, String, required: true
  parameter :scenario_id, String, required: true, schema: { description: "The scenario, or the plan's id for the baseline." }
  parameter :position_id, String, allow_blank: false, schema: { description: "Omit to open a new position." }
  parameter :role_id, String, required: true
  parameter :level_id, String, required: true
  parameter :unit_id, String, required: true
  parameter :fte, Numeric, required: true, schema: { exclusiveMinimum: 0, maximum: 1 }
  parameter :basis, String, required: true, schema: { enum: POSITION::BASES }
  parameter :cost_centre, String, schema: { maxLength: POSITION::COST_CENTRE_LENGTH }
  parameter :hiring_status, String, schema: { enum: POSITION::HIRING_STATUSES }
  parameter :target_start, String, allow_blank: false, schema: Operations::OrgGraph::DateParameter::DATE_SCHEMA

  UNDATED = "Give the seat a target start, the day it is filled from. An open seat needs one, though a backfill, " \
            "or a seat someone leaves in this step, can wait."

  # @return [Hash] `{ plan_id, scenario_id, position_id, role_id, level_id, unit_id, fte, basis, cost_centre, hiring_status, target_start, budget }`
  def perform
    position_id = params[:position_id].nil? ? SecureRandom.uuid_v7 : uuid!(:position_id)
    end_state = { role_id: uuid!(:role_id), level_id: uuid!(:level_id), unit_id: uuid!(:unit_id), fte: params[:fte], basis: params[:basis],
                  cost_centre: params[:cost_centre], hiring_status: params[:hiring_status], target_start: params[:target_start] }
    set_change!(POSITION, subject_id: position_id, end_state:) do |plan|
      known_position!(plan, position_id) unless params[:position_id].nil?
      role_and_level!(end_state)
      start_date!(plan, position_id, end_state)
    end

    stored = POSITION.end_state(end_state)
    { plan_id: plan_id!, scenario_id: scenario_id!(:scenario_id), position_id:, **stored,
      budget: ::TeamPlanning::Baseline::Position.budget_of(stored[:basis]) }
  end

  private

  def known_position!(plan, position_id)
    return if winning_change(plan, position_id, POSITION.facet)

    raise Operations::Base::ParameterError, "This scenario has no such position"
  end

  # A backfill may wait for its leaver's date, as a leaver is linked to a
  # seat that already exists, and so may any seat someone leaving in this
  # step is linked to. A leaver who went in an earlier step exempts nothing.
  # Every seat this lets through undated that no leaver dates is still on the
  # Undated seats check. Seats already undated stay so until someone
  # writes them ([#475](https://github.com/espaliahq/espalia/issues/475)), which is why
  # this lives here and not in {TeamPlanning::Events::PositionSet}: replaying
  # them must never refuse.
  def start_date!(plan, position_id, end_state)
    stored = POSITION.end_state(end_state)
    return if stored[:target_start] || stored[:basis] == "backfill" || moved_only?(plan, position_id, stored)
    raise Operations::Base::ParameterError, UNDATED if params[:position_id].nil?

    map = ::TeamPlanning::Resolution.new(context:, plan: TeamPlanningPlan.find(plan_id!), scenario_id: scenario_id!(:scenario_id)).structure(plan)
    position = map.positions.find { it.id == position_id }
    return if position && (::TeamPlanning::SeatStart.replacing?(map, position) || !undated?(map, position.with(fte: stored[:fte], target_start: nil)))

    raise Operations::Base::ParameterError, UNDATED
  end

  # A move keeps every other field, and the ruling leaves moves alone.
  def moved_only?(plan, position_id, stored)
    current = winning_change(plan, position_id, POSITION.facet)
    return false unless current.is_a?(POSITION)

    POSITION.end_state(current.data).except(:unit_id) == stored.except(:unit_id)
  end

  def undated?(map, position)
    ::TeamPlanning::SeatStart.undated(map.with(positions: map.positions.map { it.id == position.id ? position : it })).include?(position)
  end

  def role_and_level!(end_state)
    level = FrameworkState::Level.find_by(level_id: end_state[:level_id])
    raise Operations::Base::ParameterError, "No such role" unless FrameworkState::Role.exists?(role_id: end_state[:role_id])
    raise Operations::Base::ParameterError, "No such level" unless level
    raise Operations::Base::ParameterError, "That level belongs to another role" unless level.role_id == end_state[:role_id]
  end
end
