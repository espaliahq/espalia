# frozen_string_literal: true

# Moves a unit into another structure from its drawer ([#494](https://github.com/espaliahq/espalia/issues/494), [#521](https://github.com/espaliahq/espalia/issues/521)),
# changing its type and those its structure governs on the way. The drawer's move form
# sends a parent in another structure here.
class Tenant::OrgUnitStructureMovesController < ApplicationController
  include OrgUnitDrawer

  skip_before_action :set_unit, only: :new

  # GET /tenant/org_graph/units/:org_unit_id/structure_move/new?parent_id=
  #
  # Only an admin or an editor, who sees every unit, hears that one isn't
  # there. Anyone else is refused alike for a unit out of reach, retired or
  # made up, so the step doesn't say which units exist.
  def new
    authorize :org_graph, :show_units?
    @unit = OrgUnit.live.find_by(id: params[:org_unit_id])
    return set_unit if @unit.nil? && policy(:org_graph).edit_structure?
    unless @unit && policy(:org_graph).edit_unit?(@unit)
      raise Pundit::NotAuthorizedError, query: :edit_unit?, record: :org_graph, policy: policy(:org_graph)
    end

    render_drawer do |overview, rights|
      parent = overview.unit(parent_id)
      withdrawn_into, withdrawn = withdrawn_days(overview, parent, step_date)
      Views::Tenant::OrgGraph::StructureMoveStep.new(unit: @unit, overview:, rights:, effective_on: step_date,
                                                     alert: flash[:drawer_alert], parent:, withdrawn_into:, withdrawn:,
                                                     withdrawn_editable: withdrawn.nil? || may_edit_above?(overview, withdrawn_into),
                                                     to_top: params[:parent_id].blank?, carried: carried_choices)
    end
  end

  # POST /tenant/org_graph/units/:org_unit_id/structure_move
  def create
    authorize :org_graph, :show_units?
    overview = OrgGraph::UnitsOverview.new(selected_unit_id: @unit.id)
    if (prompt = withdrawn_days_prompt(overview))
      return redirect_to new_tenant_org_unit_structure_move_path(@unit, parent_id:, on: effective_on,
                                                                        **carried_choices.symbolize_keys, **comparison_params),
                         flash: { drawer_alert: prompt }
    end

    notice = moved_notice(overview)
    # Raw, so a malformed parent is refused: a nil one moves the unit to the top.
    Operations::OrgGraph::MoveUnit.call(context: pundit_user, params: with_date(
      unit_id: @unit.id, parent_id: params[:parent_id].presence, conversion:, **withdrawn_option
    ))
    redirect_to edit_tenant_org_unit_path(@unit, on: drawer_on, **comparison_params), status: :see_other, notice:
  rescue *FAILURES => e
    # Back on the move step, a parent read as absent would offer a move to the top.
    if parent_id.nil? && params[:parent_id].present?
      return redirect_to drawer_path, flash: { drawer_alert: "Choose a unit to move #{@unit.name} into." }
    end

    redirect_to new_tenant_org_unit_structure_move_path(@unit, parent_id:, on: effective_on,
                                                              **carried_choices.symbolize_keys, **comparison_params),
                flash: { drawer_alert: readable(e.message) }
  end

  private

  def parent_id = plain_param(:parent_id)

  # The structure a move beneath the parent from that day answers to on the
  # withdrawn days of the one it joins, and its rules then; none when the
  # move holds across no withdrawal of the structure it joins, or when that
  # structure's unit has gone, which the write refuses by name.
  #
  # @return [Array(String, OrgGraph::StructureAggregate::WithdrawnRules), nil]
  def withdrawn_days(overview, parent, on)
    return unless parent

    held, above = structure.structures_held_across(@unit.id, parent.id, on)
    return unless held && held == overview.structure_beneath(parent)

    return if above && overview.unit(above).nil?

    withdrawn = structure.withdrawn_rules_held_across(@unit.id, parent.id, on)
    [ above, withdrawn ] if withdrawn
  rescue ArgumentError, RuntimeError # not a date, or no rules stood above then: the write says which
    nil
  end

  # @param above [String, nil] nil for the organisation's structure
  def may_edit_above?(overview, above) = policy(:org_graph).edit_structure_of?(above && overview.unit(above))

  # A date changed on the step to one across a withdrawal arrives without the
  # withdrawn days' choices the step draws only for that date, so it goes back
  # to ask for them rather than to the write's refusal. Only for someone the
  # step would let make the move, so no one else learns of a withdrawal.
  def withdrawn_days_prompt(overview)
    return unless effective_on && parent_id && choices_param(:withdrawn_conversion).empty?
    return unless policy(:org_graph).edit_unit?(@unit)

    parent = overview.unit(parent_id)
    return unless OrgGraphPolicy::UnitRights.new(policy(:org_graph), @unit, overview).conversion_parent_choices.include?(parent)

    above, withdrawn = withdrawn_days(overview, parent, effective_on)
    return unless withdrawn && may_edit_above?(overview, above)

    into = Views::Tenant::OrgGraph::StructureStep.structure_name(overview, overview.structure_beneath(parent))
    "#{into.upcase_first} stood withdrawn on some of the days from #{effective_on}. Say what each type becomes on those days."
  end

  # Sent only while the date still holds across a withdrawal: the command
  # refuses a withdrawn conversion for any other move, and the date can change
  # after the step drew its choices.
  def withdrawn_option
    choices = choices_param(:withdrawn_conversion)
    return {} if choices.empty? || parent_id.nil?
    return {} if structure.structures_held_across(@unit.id, parent_id, effective_on || Tenant.today.iso8601).empty?

    { withdrawn_conversion: choices }
  rescue ArgumentError # not a date: the write refuses it
    {}
  end

  def structure = @structure ||= OrgGraph::Repository.new.load_structure

  # Read before the move, so it names the structure and the types it moved into.
  def moved_notice(overview)
    parent = overview.unit(parent_id)
    return "Moved." if parent_id && parent.nil?

    into = Views::Tenant::OrgGraph::StructureStep.structure_name(overview, overview.structure_beneath(parent))
    moved = "Moved #{@unit.name} into #{into}."
    return "#{moved} Their types changed." if overview.converted_with(@unit).many?

    type = OrgTaxonomyLevel.find_by(id: conversion[@unit.level_id])
    type ? "#{moved} Its type is now #{type.name}." : moved
  end
end
