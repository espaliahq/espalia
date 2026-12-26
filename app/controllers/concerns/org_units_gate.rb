# frozen_string_literal: true

# The Units view's gate, which reads the tables a structure rebuild replays.
module OrgUnitsGate
  extend ActiveSupport::Concern

  private

  # Who may open the Units view. A structure rebuild replays the units' owners,
  # so an owner reads refused meanwhile: a refusal is asked again under the
  # guard, which turns it into the rebuild's message. The policy is built
  # afresh there, so the action reads the owners the retry read.
  def authorize_units!
    authorize :org_graph, :show_units?
  rescue Pundit::NotAuthorizedError
    pundit_reset!
    structure_read { authorize :org_graph, :show_units? }
  end

  # Uncached, and clearing what the request cached, so a read this request made during a rebuild doesn't answer here.
  def structure_read(&)
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Structure::PROJECTION_NAME) do
      ActiveRecord::Base.connection.clear_query_cache
      ActiveRecord::Base.uncached(&)
    end
  end
end
