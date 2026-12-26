# frozen_string_literal: true

# The Units view's gate, which reads the tables a structure rebuild replays.
module OrgUnitsGate
  extend ActiveSupport::Concern

  private

  # Who may open the Units view. Asked under the structure guard for
  # everyone, so while a rebuild runs the view gives its message.
  def authorize_units! = structure_read { authorize :org_graph, :show_units? }

  def structure_read(&) = OrgGraph::Projections::Structure.read(&)

  # A unit not yet replayed by a structure rebuild is looked for again under
  # the guard, so it reads as the rebuild rather than as missing.
  #
  # @return [OrgUnit, nil]
  def live_unit(id) = OrgUnit.live.find_by(id:) || structure_read { OrgUnit.live.find_by(id:) }
end
