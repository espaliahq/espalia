# frozen_string_literal: true

# What the viewer may change in one unit's drawer (#124), resolved from
# {OrgGraphPolicy} so the view only reads flags. The commands check again.
#
# A unit an HRIS supplies keeps its name and parent there. Its owners, and
# the members someone added by hand, stay editable here (#115).
class OrgGraphPolicy::UnitRights
  # @param policy [OrgGraphPolicy]
  # @param unit [OrgUnit]
  # @param overview [OrgGraph::UnitsOverview] the live units, for destinations
  def initialize(policy, unit, overview)
    @policy = policy
    @unit = unit
    @overview = overview
  end

  # @return [Boolean]
  def rename? = @unit.held_by_espalia? && @policy.edit_unit?(@unit)

  # @return [Boolean]
  # @param on [String, nil] the drawer's date; a past one adds {#dated_parent_choices}
  def move?(on = nil)
    rename? && (parent_choices.any? || root_choice? || conversion_parent_choices.any? || root_conversion_choice? ||
                dated_parent_choices(on).any?)
  end

  # Whether the viewer sees allocations and job titles: people's facts are
  # for admins and editors.
  #
  # @return [Boolean]
  def people? = @policy.edit_structure?

  # Whether a member's name opens their drawer, as it does for their manager.
  #
  # @param person [Person]
  # @return [Boolean]
  def person?(person) = @policy.show_person?(person)

  # Give the unit a structure of its own, or withdraw it ([#494](https://github.com/espaliahq/espalia/issues/494)).
  #
  # @return [Boolean]
  def structure? = @policy.edit_structure_of?(@unit)

  # @return [Boolean]
  def change_type?
    return false unless @unit.held_by_espalia?

    structure_unit_id = @overview.structure_unit_of(@unit)
    @policy.change_unit_kind?(structure_unit_id && @overview.unit(structure_unit_id)) && type_choices.size > 1
  end

  # The types the unit may take today, from the structure in force where it
  # sits: its own, and each type Espalia supplies that may sit there and that
  # every live sub-unit may sit under. A unit that declares a structure seats
  # its sub-units at that structure's top, so they constrain nothing. The
  # command also checks the days from the chosen date.
  #
  # @return [Array<OrgGraph::Taxonomy::Kind>] top first
  def type_choices
    @type_choices ||= begin
      taxonomy = @overview.taxonomy(@unit)
      parent_kind = @overview.seated_parent_kind(@unit.parent)
      child_kinds = @overview.declares_structure?(@unit) ? [] : @overview.children_of(@unit).map(&:level_id).uniq
      taxonomy.kinds.select do |kind|
        next true if kind.id == @unit.level_id

        kind.provider == OrgGraph::Taxonomy::ESPALIA &&
          (parent_kind ? taxonomy.allows?(kind.id, beneath: parent_kind) : kind.top?) &&
          child_kinds.all? { taxonomy.allows?(it, beneath: kind.id) }
      end
    end
  end

  # Create a unit beneath this one ([#1015](https://github.com/espaliahq/espalia/issues/1015)).
  #
  # @return [Boolean]
  def create_beneath? = @policy.create_unit?(@unit)

  # @return [Boolean]
  def owners? = @policy.edit_unit?(@unit)

  # A manager may add their own reports to any unit; the command refuses
  # anyone else.
  #
  # @return [Boolean]
  def add_members? = @policy.edit_unit?(@unit) || @policy.manages_someone?

  # Where the unit may move: any live unit of a kind its own kind may sit
  # under, outside its own subtree and within the structure in force where
  # it sits, that the viewer may put a unit under. Moving into another
  # structure converts the unit, which this drawer doesn't offer.
  #
  # @return [Array<OrgUnit>] in tree order
  def parent_choices
    @parent_choices ||= begin
      subtree = [ @unit, *@overview.descendants_of(@unit) ]
      @overview.in_tree_order.select do |unit|
        may_sit_under?(unit) && subtree.exclude?(unit) && @policy.create_unit?(unit)
      end
    end
  end

  # Where the unit may move into another structure, the organisation's
  # included, changing its type and those its structure governs on the way
  # ([#521](https://github.com/espaliahq/espalia/issues/521)). A unit with a structure of its own takes a type and keeps
  # its structure. Each needs the right to change both structures.
  #
  # @return [Array<OrgUnit>] in tree order
  def conversion_parent_choices
    @conversion_parent_choices ||= begin
      from = @overview.structure_unit_of(@unit)
      if !may_cross_from?(from)
        []
      else
        subtree = [ @unit, *@overview.descendants_of(@unit) ]
        @overview.in_tree_order.select do |unit|
          into = @overview.structure_beneath(unit)
          into != from && subtree.exclude?(unit) && @policy.create_unit?(unit) && may_edit_structure?(into)
        end
      end
    end
  end

  # Whether the unit may move beneath the parent into the structure named:
  # the one in force beneath it today, or, for a move dated into a structure
  # since withdrawn, that one ([#988](https://github.com/espaliahq/espalia/issues/988)). Each needs the right to change both structures.
  #
  # @param parent [OrgUnit]
  # @param into [String, nil] the structure's unit; nil for the organisation's
  # @return [Boolean]
  def conversion_parent?(parent, into)
    return conversion_parent_choices.include?(parent) if into == @overview.structure_beneath(parent)

    from = @overview.structure_unit_of(@unit)
    into != from && may_cross_from?(from) && [ @unit, *@overview.descendants_of(@unit) ].exclude?(parent) &&
      @policy.create_unit?(parent) && may_edit_structure?(into)
  end

  # Parents the unit fits beneath only on a past day: each whose own structure
  # stood declared then and stands withdrawn today, so neither list for today
  # holds it ([#1165](https://github.com/espaliahq/espalia/issues/1165)). Only
  # for someone who may change that structure and the one above it, as the
  # step requires, so no one else learns of the withdrawal; and only where the
  # move would work, so not on a day either side refuses it, nor where none of
  # the types the step offers fits.
  #
  # @param on [String, nil] ISO date
  # @return [Array<OrgUnit>] in tree order; empty for today, a later day or no day
  def dated_parent_choices(on)
    (@dated_parent_choices ||= {})[on] ||= past?(on) ? dated_parents(on) : []
  end

  # The structure a move beneath the parent from that day holds across a
  # withdrawal of, and the one above it, as the structure-move step reads
  # them: both still live, and the held one either the structure beneath the
  # parent today or one no longer declared.
  #
  # @param structure [OrgGraph::StructureAggregate]
  # @param parent [OrgUnit]
  # @param on [String] ISO date
  # @return [Array(String, String), Array(String, nil), nil] nil when the
  #   move holds across no withdrawal the step would describe
  def held_structures(structure, parent, on)
    held, above = structure.structures_held_across(@unit.id, parent.id, on)
    return unless held && @overview.unit(held)
    return if above && @overview.unit(above).nil?

    [ held, above ] if held == @overview.structure_beneath(parent) || !@overview.declares_structure?(@overview.unit(held))
  end

  # Whether the unit may move out of a unit's own structure to the top of the
  # organisation's, taking a type that may sit there ([#521](https://github.com/espaliahq/espalia/issues/521)).
  #
  # @return [Boolean]
  def root_conversion_choice?
    return @root_conversion_choice if defined?(@root_conversion_choice)

    from = @overview.structure_unit_of(@unit)
    @root_conversion_choice = !from.nil? && may_cross_from?(from) && may_edit_structure?(nil) && @policy.create_unit?(nil) &&
                              @overview.taxonomy_of(nil).kinds.any? { it.provider == OrgGraph::Taxonomy::ESPALIA && it.top? }
  end

  # @return [Boolean] whether the unit may sit at the root
  def root_choice?
    @overview.structure_unit_of(@unit).nil? && @overview.taxonomy.may_be_top?(@unit.level_id) && @policy.create_unit?(nil)
  end

  # The commands refuse any change to a forgotten person's membership, so
  # no one is offered one ([#717](https://github.com/espaliahq/espalia/issues/717)).
  #
  # @param membership [OrgMembership]
  # @return [Boolean] whether the viewer may move or remove it
  def member?(membership)
    membership.provider == OrgGraph::StructureAggregate::ESPALIA && !membership.person&.forgotten? &&
      @policy.edit_membership?(membership.person, @unit)
  end

  # @param membership [OrgMembership]
  # @return [Array<OrgUnit>] the units the viewer may move it to, in tree order
  def destinations(membership)
    return [] unless member?(membership)

    @overview.in_tree_order.select do |unit|
      unit != @unit && @policy.move_membership?(membership.person, @unit, unit)
    end
  end

  # Retire, merge or split. An HRIS that mirrors the unit holds its shape.
  #
  # @return [Boolean]
  def reshape? = @unit.held_by_espalia? && @policy.edit_unit?(@unit)

  # @return [Boolean]
  def split? = reshape? && @policy.create_unit?(@unit.parent)

  # @return [Boolean]
  def merge? = reshape? && merge_targets.any?

  # The units it may merge into: any other live unit outside its subtree
  # that Espalia holds and the viewer may edit.
  #
  # @return [Array<OrgUnit>] in tree order
  def merge_targets
    @merge_targets ||= begin
      subtree = [ @unit, *@overview.descendants_of(@unit) ]
      @overview.in_tree_order.select do |unit|
        subtree.exclude?(unit) && unit.held_by_espalia? && @policy.edit_unit?(unit)
      end
    end
  end

  private

  # An HRIS keeps the type of a unit it supplies, so none may convert.
  def may_cross_from?(from)
    rename? && @overview.converted_with(@unit).all?(&:held_by_espalia?) && may_edit_structure?(from)
  end

  def past?(on)
    on.present? && Date.iso8601(on) < Tenant.today
  rescue ArgumentError
    false
  end

  def dated_parents(on)
    from = @overview.structure_unit_of(@unit)
    return [] unless may_cross_from?(from)

    structure = OrgGraph::Repository.new.load_structure
    offered = parent_choices + conversion_parent_choices
    @overview.in_tree_order.select do |parent|
      next false if offered.include?(parent)

      held, above = held_across(structure, parent, on)
      held && held != from && conversion_parent?(parent, held) && may_edit_structure?(above) &&
        fits_held?(structure, parent, on) && fits_withdrawn?(structure, parent, on)
    end
  end

  # A history the aggregate can't read for this parent leaves it out, rather
  # than taking the drawer down.
  def held_across(structure, parent, on)
    held_structures(structure, parent, on) || []
  rescue OrgGraph::StructureAggregate::UnreadableHistory, ArgumentError
    []
  end

  # As the step offers the moved unit's withdrawn type: one the user may
  # change, or the type it holds, that fits on every withdrawn day.
  def fits_withdrawn?(structure, parent, on)
    held = structure.withdrawn_rules_held_across(@unit.id, parent.id, on)
    held.present? && [ *held.changeable_kind_ids, @unit.level_id ].intersect?(held.fitting_kind_ids)
  rescue OrgGraph::StructureAggregate::UnreadableHistory, ArgumentError
    false
  end

  def fits_held?(structure, parent, on)
    held = structure.declared_rules_held_across(@unit.id, parent.id, on)
    held.present? && held.changeable_kind_ids.intersect?(held.fitting_kind_ids)
  rescue OrgGraph::StructureAggregate::UnreadableHistory, ArgumentError
    false
  end

  def may_edit_structure?(structure_unit_id) = @policy.edit_structure_of?(structure_unit_id && @overview.unit(structure_unit_id))

  def may_sit_under?(unit)
    return false unless @overview.structure_beneath(unit) == @overview.structure_unit_of(@unit)

    parent_kind = @overview.seated_parent_kind(unit)
    taxonomy = @overview.taxonomy(@unit)
    parent_kind ? taxonomy.allows?(@unit.level_id, beneath: parent_kind) : taxonomy.may_be_top?(@unit.level_id)
  end
end
