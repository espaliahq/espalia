# frozen_string_literal: true

# The retired units a viewer may open (#790): one's own page, and the lists
# that link to them. Each list names only units {OrgGraphPolicy#show_retired_unit?}
# admits, and any other id reads as not found.
#
# @example
#   OrgGraph::RetiredUnits.new(policy(:org_graph)).beneath(unit)
class OrgGraph::RetiredUnits
  # @param policy [OrgGraphPolicy]
  def initialize(policy)
    @policy = policy
  end

  # @param id [String, nil]
  # @return [OrgUnit]
  # @raise [ActiveRecord::RecordNotFound] for a live unit, an id that names no
  #   unit, or a unit the viewer can't open
  def find(id)
    unit = OrgUnit.find_by(id:)
    return unit if @policy.show_retired_unit?(unit)

    raise ActiveRecord::RecordNotFound.new("Couldn't find OrgUnit", OrgUnit.name)
  end

  # @param unit [OrgUnit]
  # @return [Array<OrgUnit>] its retired sub-units the viewer may open, the
  #   latest retired first
  def beneath(unit)
    openable(OrgUnit.where(parent_id: unit.id).where.not(retired_on: nil).order(retired_on: :desc, name: :asc))
  end

  # @return [Array<OrgUnit>] the retired units that sat at the top of the tree,
  #   which no unit's list holds, the latest retired first
  def top_level
    openable(OrgUnit.where(parent_id: nil).where.not(retired_on: nil).order(retired_on: :desc, name: :asc))
  end

  # @param units [Enumerable<OrgUnit>]
  # @return [Array<OrgUnit>] those the viewer may open, in the order given
  def openable(units) = units.select { @policy.show_retired_unit?(it) }
end
