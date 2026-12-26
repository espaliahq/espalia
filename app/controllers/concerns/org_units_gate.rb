# frozen_string_literal: true

# The Units view's gate, which reads the tables a structure rebuild replays.
module OrgUnitsGate
  extend ActiveSupport::Concern

  private

  # Who may open the Units view. A structure rebuild replays the units' owners,
  # so an owner reads refused meanwhile: a refusal is asked again under the
  # guard, which turns it into the rebuild's message. The policy is built
  # afresh there, so the action reads the owners the retry read.
  def authorize_units! = asked_again_under_guard { authorize :org_graph, :show_units? }

  # @yield a check that raises Pundit::NotAuthorizedError to refuse
  def asked_again_under_guard
    yield
  rescue Pundit::NotAuthorizedError
    pundit_reset!
    structure_read { yield }
  end

  def structure_read(&) = OrgGraph::Projections::Structure.read(&)

  # A unit not yet replayed by a structure rebuild is looked for again under
  # the guard, so it reads as the rebuild rather than as missing.
  #
  # @return [OrgUnit, nil]
  def live_unit(id) = OrgUnit.live.find_by(id:) || structure_read { OrgUnit.live.find_by(id:) }
end
