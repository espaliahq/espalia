# frozen_string_literal: true

# Who may change the Org Graph: a tenant's units, its taxonomy and providers,
# and the memberships and facts of its people.
#
# Authorize against the `:org_graph` symbol. A unit predicate takes the
# {OrgUnit} it acts on, a membership predicate the {Person} and the unit.
#
# - A tenant admin or an Org Graph editor may change anything but where a fact
#   or a level comes from, which only a tenant admin chooses.
# - A unit's owners, and everyone above them in the current reporting line,
#   may change that unit and every unit beneath it, its structure included
#   ({Reach}). Owning any unit up the chain counts.
# - A person's manager chain may change that person's memberships, in units
#   they have no rights over, while the person is active and remembered.
#
# Every member passes `show?`; the Units view and its reads need `show_units?`,
# which also admits an active member with an active, remembered person
# anywhere below them in the reporting line
# ([#632](https://github.com/espaliahq/espalia/issues/632)).
#
# @example
#   authorize :org_graph, :show?
#   OrgGraphPolicy.new(context, :org_graph).edit_unit?(unit)
class OrgGraphPolicy < ApplicationPolicy
  # @return [Boolean]
  def show? = tenant_member?

  # The Units view, its drawers and its MCP reads, for anyone who holds a
  # right in the Org Graph: an admin, an editor, an active person whose
  # {Reach} covers a unit, or one who manages someone and so may place them.
  # Opening it to {#show?} is a later decision (#80).
  #
  # @return [Boolean]
  def show_units?
    edit_structure? || (active_member? && reach.owned_unit_ids.any?) || manages_someone?
  end

  # Whether the viewer, while active, has an active, remembered person
  # anywhere below them, whom they may place. The chain runs through a
  # manager who has left, as {#show_person?} does.
  #
  # @return [Boolean]
  def manages_someone?
    return @manages_someone if defined?(@manages_someone)

    @manages_someone = active_member? &&
                       (Person.active.remembered.exists?(manager_id: person.id) || report_ids.any?)
  end

  # A retired unit's activity (#790), for whoever opens the Units view, where
  # they read it the day before it retired. Changing it back stays
  # {#edit_structure?}'s.
  #
  # @param unit [OrgUnit, nil]
  # @return [Boolean]
  def show_retired_unit?(unit) = unit.present? && unit.retired? && show_units?

  # A person's drawer: their teams, for an admin, an editor or their manager
  # chain while they are active and remembered. Their facts and history stay
  # with the first two.
  #
  # @param member [Person]
  # @return [Boolean]
  def show_person?(member) = edit_structure? || report_ids.include?(member&.id)

  # The settings screen. An editor sees the levels and freshness panels; the
  # sources, editors, forgetting and handover panels stay an admin's, as each
  # panel's write keeps its own predicate.
  #
  # @return [Boolean]
  def edit_settings? = edit_structure?

  # Add a type to the organisation's structure, rename one or say where it
  # may sit.
  #
  # @return [Boolean]
  def edit_taxonomy? = edit_structure_of?(nil)

  # Declare, withdraw or edit the structure a unit gives the units beneath it
  # (#494), or, given nil, the organisation's own.
  #
  # @param unit [OrgUnit, nil] the declaring unit, nil for the organisation's
  # @return [Boolean]
  def edit_structure_of?(unit)
    edit_structure? || (unit.present? && active_member? && reach.covers?(unit))
  end

  # Choose who supplies a fact or a structure level, and read the HRIS
  # fields to choose from.
  #
  # @return [Boolean]
  def choose_source? = tenant_admin?

  # Units at the root, and people's facts.
  #
  # @return [Boolean]
  def edit_structure?
    tenant_admin? || context.org_graph_editor?
  end

  # Mark someone as left, or back. Only an admin may for someone whose
  # leaving ends an admin's access, since an editor can't change roles.
  #
  # @param person [Person]
  # @return [Boolean]
  def mark_status?(person)
    edit_structure? && (tenant_admin? || !person.reaches_admin?)
  end

  # Rename, retire, or name and remove owners.
  #
  # @param unit [OrgUnit, nil] nil for a unit the Org Graph doesn't hold,
  #   which only an admin or an editor may name
  # @return [Boolean]
  def edit_unit?(unit)
    edit_structure? || (active_member? && reach.covers?(unit))
  end

  # @param parent [OrgUnit, nil] nil for a unit at the root
  # @return [Boolean]
  def create_unit?(parent)
    parent ? edit_unit?(parent) : edit_structure?
  end

  # A move needs rights at both ends: on the unit, and where it lands.
  #
  # @param unit [OrgUnit]
  # @param new_parent [OrgUnit, nil] nil for a move to the root
  # @return [Boolean]
  def move_unit?(unit, new_parent)
    edit_unit?(unit) && create_unit?(new_parent)
  end

  # A unit's type is part of the structure in force where it sits, so
  # retyping it needs the right to change that structure.
  #
  # @param structure_unit [OrgUnit, nil] the unit whose structure is in force,
  #   nil for the organisation's
  # @return [Boolean]
  def change_unit_kind?(structure_unit) = edit_structure_of?(structure_unit)

  # @param units [Enumerable<OrgUnit>] every predecessor and successor
  # @return [Boolean]
  def record_succession?(units)
    units.all? { |unit| edit_unit?(unit) }
  end

  # Place a person in a unit, or end their membership of it.
  #
  # @param member [Person]
  # @param unit [OrgUnit]
  # @return [Boolean]
  def edit_membership?(member, unit)
    edit_structure? || (member.present? && place?(member, unit))
  end

  # @param member [Person]
  # @param unit [OrgUnit]
  # @return [Boolean] whether the caller's rights over the unit, or over the
  #   member as their manager, let them place the member there
  def place?(member, unit)
    edit_unit?(unit) || manages?(member)
  end

  # @param member [Person]
  # @param from_unit [OrgUnit]
  # @param to_unit [OrgUnit]
  # @return [Boolean]
  def move_membership?(member, from_unit, to_unit)
    edit_structure? || (member.present? && ((edit_unit?(from_unit) && edit_unit?(to_unit)) || manages?(member)))
  end

  private

  def active_member? = tenant_member? && person&.status == "active"

  def reach
    @reach ||= OrgGraphPolicy::Reach.new(person)
  end

  # One query for a page that asks about every name it lists. The walk runs
  # through a manager who has left, so their active reports stay reachable.
  def report_ids
    @report_ids ||= active_member? ? person.line_below.active.pluck(:id).to_set : Set.new
  end

  # A report who has left or was forgotten has nothing left to place.
  def manages?(member) = member.present? && report_ids.include?(member.id)
end
