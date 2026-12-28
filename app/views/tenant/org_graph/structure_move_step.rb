# frozen_string_literal: true

# Moves a unit into another structure ([#494](https://github.com/espaliahq/espalia/issues/494), [#521](https://github.com/espaliahq/espalia/issues/521)): it and every unit
# its structure governs change type on the way, so the step asks what each
# type becomes. A type the units last held in the structure they join comes
# preselected, so a move back puts each where it was. A move dated across a
# withdrawal of that structure also asks what each type is on the withdrawn
# days, beneath the parent in the structure above ([#983](https://github.com/espaliahq/espalia/issues/983)). A move dated into a
# structure that stands withdrawn today asks its declared days from that
# structure's rules as they stood ([#988](https://github.com/espaliahq/espalia/issues/988)).
class Views::Tenant::OrgGraph::StructureMoveStep < Views::Tenant::OrgGraph::StructureStep
  # @param parent [OrgUnit, nil] where it moves
  # @param to_top [Boolean] whether it moves to the top of the organisation's
  #   structure; a parent that is no longer live never means the top
  # @param declared_into [String, nil] the structure the move joins on its
  #   declared days when that structure stands withdrawn today; nil for the
  #   one in force beneath the parent
  # @param declared [OrgGraph::StructureAggregate::HeldRules, nil] its rules
  #   and the types it accepts on those days
  # @param refused [String, nil] why the aggregate refuses a move into that
  #   structure from this date; the step then asks only for another date
  # @param starts_withdrawn [Boolean] whether that structure stood withdrawn on
  #   the move's first day, declared only on later ones
  # @param withdrawn_into [String, nil] the structure the withdrawn days answer
  #   to; nil for the organisation's
  # @param withdrawn [OrgGraph::StructureAggregate::HeldRules, nil] its
  #   rules and the types it accepts on those days; nil when the date holds
  #   across no withdrawal
  # @param withdrawn_editable [Boolean] whether the viewer may change that
  #   structure, which the move also does
  def initialize(parent:, to_top:, declared_into: nil, declared: nil, refused: nil, starts_withdrawn: false, withdrawn_into: nil,
                 withdrawn: nil, withdrawn_editable: true, **)
    super(**)
    @starts_withdrawn = starts_withdrawn
    @parent = parent
    @to_top = to_top
    @declared_into = declared_into
    @declared = declared
    @refused = refused
    @withdrawn_into = withdrawn_into
    @withdrawn = withdrawn
    @withdrawn_editable = withdrawn_editable
  end

  private

  def title = "Move #{@unit.name}"

  def allowed? = parent_allowed? && (@withdrawn.nil? || @withdrawn_editable)

  def parent_allowed? = @to_top ? @rights.root_conversion_choice? : @parent && @rights.conversion_parent?(@parent, into_id)

  def not_allowed_because
    return "#{@unit.name} can't move into another structure from here. Choose a parent in its drawer." unless parent_allowed?

    "From that date the move also changes #{structure_name(@withdrawn_into)} on the days #{structure_name(into_id)} " \
      "stood withdrawn, and you can't change it. Choose a later date."
  end

  def from_id = @overview.structure_unit_of(@unit)

  def into_id = @declared_into || @overview.structure_beneath(@parent)

  def into_kinds
    return @declared.rules.kinds.select { @declared.changeable_kind_ids.include?(it.id) } if @declared

    @overview.taxonomy_of(into_id).kinds.select { it.provider == ::OrgGraph::Taxonomy::ESPALIA }
  end

  def body
    moved = @overview.converted_with(@unit)
    taken = moved.one? ? "it" : "it and the #{moved.size - 1} #{'unit'.pluralize(moved.size - 1)} beneath it"
    changes = moved.one? ? "it changes" : "each changes"
    p(class: "text-sm text-default") do
      if (@declared || @refused) && @starts_withdrawn
        "Moving #{@unit.name} under #{@parent.name} from #{@effective_on} takes #{taken} out of #{structure_name(from_id)} " \
          "into #{structure_name(into_id)} on the days that structure stood declared. It stood withdrawn on #{@effective_on} " \
          "and stands withdrawn today, so #{changes} type on those days."
      elsif @declared || @refused
        "Moving #{@unit.name} under #{@parent.name} from #{@effective_on} takes #{taken} out of #{structure_name(from_id)} " \
          "into #{structure_name(into_id)}, which stood declared then and stands withdrawn today, so #{changes} type."
      elsif @parent
        "Moving #{@unit.name} under #{@parent.name} takes #{taken} out of #{structure_name(from_id)} " \
          "into #{structure_name(into_id)}, so #{changes} type."
      else
        "Moving #{@unit.name} to the top of #{structure_name(nil)} takes #{taken} out of #{structure_name(from_id)}, so #{changes} type."
      end
    end
    return another_date if @refused

    keeping(moved)
    step_form(tenant_org_unit_structure_move_path(@unit), class: "space-y-4") do
      input(type: "hidden", name: "parent_id", value: @parent&.id.to_s)
      conversion_fieldset(moved, "Each type in #{structure_name(from_id)} becomes a type in #{structure_name(into_id)}") do |type, id|
        kinds = type.id == @unit.level_id ? own_kinds : into_kinds
        type_select("conversion[#{type.id}]", id, kinds, selected: preselect("conversion", type, kinds, previous_type(moved, type, kinds), same_name(type, kinds)))
      end
      withdrawn_choices(moved) if @withdrawn
      date_field
      submit(title)
    end
  end

  # The aggregate's refusal names the day to date the move from. The drawer's
  # move takes the new date, so one still crossing comes back here and any
  # other is a plain move with the drawer's own checks.
  def another_date
    p(id: "org-unit-step-refused", class: "text-sm text-default") { "#{@refused}." }
    step_form(tenant_org_unit_path(@unit), class: "space-y-4") do
      input(type: "hidden", name: "_method", value: "patch")
      input(type: "hidden", name: "org_unit[parent_id]", value: @parent.id)
      date_field
      submit(title)
    end
  end

  # The withdrawn days follow the structure above, where a type it holds may stay.
  def withdrawn_choices(moved)
    p(class: "text-sm text-default") do
      "#{structure_name(into_id).upcase_first} stood withdrawn on some of the days from #{@effective_on}. " \
        "On those days #{moved.one? ? 'it sits' : 'they sit'} in #{structure_name(@withdrawn_into)}."
    end
    legend_text = "On the days #{structure_name(into_id)} stood withdrawn, each type becomes a type in #{structure_name(@withdrawn_into)}"
    conversion_fieldset(moved, legend_text, prefix: "org-unit-withdrawn-convert", id: "org-unit-withdrawn-conversion") do |type, id|
      kinds = withdrawn_kinds(type, moved)
      type_select("withdrawn_conversion[#{type.id}]", id, kinds,
                  selected: preselect("withdrawn_conversion", type, kinds, type.id, same_name(type, kinds)))
    end
  end

  # Those the user may choose, and the moved unit's own type only where it may
  # sit beneath the parent on those days, as {#own_kinds} does for the rest.
  def withdrawn_kinds(type, moved)
    kinds = @withdrawn.rules.kinds.select { @withdrawn.changeable_kind_ids.include?(it.id) || it.id == type.id }
    return kinds unless type.id == moved.first.level_id

    fitting = kinds.select { @withdrawn.fitting_kind_ids.include?(it.id) }
    fitting.presence || kinds
  end

  def keeping(moved)
    declaring = moved.select { @overview.declares_structure?(it) }
    return if declaring.empty?

    p(class: "text-sm text-muted") do
      "#{declaring.map(&:name).to_sentence} #{declaring.one? ? 'keeps its' : 'keep their'} own structure, " \
        "and the units in it keep their types."
    end
  end

  # The types the unit itself may take where it lands. The command refuses
  # the rest; when none fits, the full list lets it say why.
  def own_kinds
    return into_kinds.select { @declared.fitting_kind_ids.include?(it.id) }.presence || into_kinds if @declared

    taxonomy = @overview.taxonomy_of(into_id)
    parent_kind = @overview.seated_parent_kind(@parent)
    fitting = into_kinds.select { parent_kind ? taxonomy.allows?(it.id, beneath: parent_kind) : it.top? }
    fitting.presence || into_kinds
  end

  # The type of the structure it joins that every unit of this type held
  # there last, when each held one and they agree.
  def previous_type(moved, type, kinds)
    @held ||= @overview.last_held_among(moved, into_kinds)
    held = moved.select { it.level_id == type.id }.map { @held[it.id] }.uniq
    held.sole if held.one? && kinds.any? { it.id == held.sole }
  end
end
