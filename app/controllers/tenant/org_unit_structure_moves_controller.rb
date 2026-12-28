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
    authorize_units!
    @unit = live_unit(params[:org_unit_id])
    return set_unit if @unit.nil? && policy(:org_graph).edit_structure?
    unless @unit && policy(:org_graph).edit_unit?(@unit)
      raise Pundit::NotAuthorizedError, query: :edit_unit?, record: :org_graph, policy: policy(:org_graph)
    end

    render_drawer do |overview, rights|
      parent = overview.unit(parent_id)
      declared_into, declared, refused = declared_days(overview, parent, step_date)
      withdrawn_into, withdrawn = withdrawn_days(overview, parent, step_date) unless refused
      Views::Tenant::OrgGraph::StructureMoveStep.new(unit: @unit, overview:, rights:, effective_on: step_date,
                                                     alert: flash[:drawer_alert], parent:, declared_into:, declared:, refused:,
                                                     starts_withdrawn: declared_into.present? && !stood_declared?(declared_into, step_date),
                                                     withdrawn_into:, withdrawn:,
                                                     withdrawn_editable: withdrawn.nil? || may_edit_above?(overview, withdrawn_into),
                                                     to_top: params[:parent_id].blank?, carried: carried_choices)
    end
  end

  # POST /tenant/org_graph/units/:org_unit_id/structure_move
  def create
    authorize_units!
    return plain_move unless crosses?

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

  # A date changed on the step to one when the move no longer crosses
  # structures leaves nothing for the step to ask. A parent or date that
  # isn't a plain value stays here, where the write refuses it.
  def crosses?
    return true if parent_id.nil? || (effective_on.nil? && params[:effective_on].present?)

    crosses_structures?(parent_id)
  end

  def plain_move
    write(notice: "Moved.") do
      Operations::OrgGraph::MoveUnit.call(context: pundit_user, params: with_date(unit_id: @unit.id, parent_id:))
    end
  end

  # The structure a move beneath the parent from that day joins when it holds
  # across a withdrawal, and the one above it: the structure in force beneath
  # the parent today, or one that stood declared on that day and stands
  # withdrawn today ([#988](https://github.com/espaliahq/espalia/issues/988)). None when either's unit has gone, which
  # the write refuses by name.
  #
  # @return [Array(String, String), nil] the structure above is nil for the organisation's
  def held_structures(overview, parent, on)
    held, above = structure.structures_held_across(@unit.id, parent.id, on)
    return unless held && overview.unit(held)
    return if above && overview.unit(above).nil?

    [ held, above ] if held == overview.structure_beneath(parent) || !overview.declares_structure?(overview.unit(held))
  end

  # The structure a move beneath the parent from that day joins on its
  # declared days, and its rules then, when that structure stands withdrawn
  # today, so the tree today doesn't show it; none otherwise. A move the
  # aggregate refuses for that date still names the structure, with the
  # refusal in place of the rules, so the step doesn't describe another move.
  #
  # @return [Array(String, OrgGraph::StructureAggregate::HeldRules, nil), Array(String, nil, String), nil]
  def declared_days(overview, parent, on)
    return unless parent

    held, = held_structures(overview, parent, on)
    return unless held && held != overview.structure_beneath(parent)

    begin
      declared = structure.declared_rules_held_across(@unit.id, parent.id, on)
      [ held, declared, nil ] if declared
    rescue RuntimeError => e
      [ held, nil, e.message ]
    end
  rescue ArgumentError # not a date: the write refuses it
    nil
  end

  # The structure a move beneath the parent from that day answers to on the
  # withdrawn days of the one it joins, and its rules then; none when the
  # move holds across no withdrawal of the structure it joins.
  #
  # @return [Array(String, OrgGraph::StructureAggregate::HeldRules), nil]
  def withdrawn_days(overview, parent, on)
    return unless parent

    held = held_structures(overview, parent, on) or return
    above = held.last
    withdrawn = structure.withdrawn_rules_held_across(@unit.id, parent.id, on)
    [ above, withdrawn ] if withdrawn
  rescue ArgumentError, RuntimeError # not a date, or no rules stood above then: the write says which
    nil
  end

  # The structure the move joins: on its declared days, when that structure
  # stands withdrawn today; else the one in force beneath the parent.
  def joined(overview, parent, on) = declared_days(overview, parent, on)&.first || overview.structure_beneath(parent)

  # Whether the structure stood declared on the move's first day. A move
  # across one declared, withdrawn and declared again can start on a withdrawn day.
  def stood_declared?(structure_unit_id, on)
    OrgFactPeriod.current.in_effect_on(Date.iso8601(on.to_s))
                 .where(subject_type: OrgGraph::Projections::History::LEVEL, fact: "kind")
                 .exists?([ "value->>'structure_unit_id' = ?", structure_unit_id ])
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

    parent = overview.unit(parent_id) or return
    into_id = joined(overview, parent, effective_on)
    return unless OrgGraphPolicy::UnitRights.new(policy(:org_graph), @unit, overview).conversion_parent?(parent, into_id)

    above, withdrawn = withdrawn_days(overview, parent, effective_on)
    return unless withdrawn && may_edit_above?(overview, above)

    into = Views::Tenant::OrgGraph::StructureStep.structure_name(overview, into_id)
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

    on = effective_on || Tenant.today.iso8601
    if parent && (declared_into, declared = declared_days(overview, parent, on)) && declared
      into = Views::Tenant::OrgGraph::StructureStep.structure_name(overview, declared_into)
      return "Moved #{@unit.name} into #{into} from #{on}." if stood_declared?(declared_into, on)

      return "Moved #{@unit.name} under #{parent.name} from #{on}, into #{into} on the days it stood declared."
    end

    into = Views::Tenant::OrgGraph::StructureStep.structure_name(overview, overview.structure_beneath(parent))
    moved = "Moved #{@unit.name} into #{into}."
    return "#{moved} Their types changed." if overview.converted_with(@unit).many?

    type = OrgTaxonomyLevel.find_by(id: conversion[@unit.level_id])
    type ? "#{moved} Its type is now #{type.name}." : moved
  end
end
