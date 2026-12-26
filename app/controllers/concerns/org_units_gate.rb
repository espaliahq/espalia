# frozen_string_literal: true

# The Units view's gate, which reads the tables a structure rebuild replays.
module OrgUnitsGate
  extend ActiveSupport::Concern

  private

  # Who may open the Units view.
  def authorize_units! = units_read { authorize :org_graph, :show_units? }

  # Everyone but an admin or an editor reads their rights from the owners and
  # units a structure rebuild replays, so they wait for it to end: every right
  # the request asks after this reads the owners as the rebuild left them.
  def units_read(&) = policy(:org_graph).edit_structure? ? yield : structure_read(&)

  def structure_read(&) = OrgGraph::Projections::Structure.read(&)

  # A unit not yet replayed by a structure rebuild is looked for again under
  # the guard, so it reads as the rebuild rather than as missing.
  #
  # @return [OrgUnit, nil]
  def live_unit(id) = OrgUnit.live.find_by(id:) || structure_read { OrgUnit.live.find_by(id:) }
end
