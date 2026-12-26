# frozen_string_literal: true

# Synchronous handler: ends the MCP access of a person's logins when the Org
# Graph records them leaving, recording them as already gone, or taking them
# back. A return that replaces another moves a date for someone already back,
# so it leaves their access alone. The people columns projection writes the
# status with update_all, so no Person callback sees it. Reads only the
# person's link and address, never their status, so it holds whether it runs
# before or after that projection.
# A tenant whose people the Org Graph doesn't project keeps the status the
# HRIS writes, and the Person callback covers it.
#
# NEVER replayed on projection rebuild: a rebuild would end the access a
# returner has since been given. It is subscribed, not registered in
# `Projections::Registry::REPLAYABLE`.
#
class OrgGraph::SyncHandlers::LeaverMcpAccess
  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned, OrgGraph::Events::PersonRecorded ]
  end

  # @param event [OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned, OrgGraph::Events::PersonRecorded]
  def call(event)
    return if event.is_a?(OrgGraph::Events::PersonRecorded) && event.data[:employment_status] != "left"
    return if event.data[:replaces_return]

    tenant = Tenant.find(event.metadata[:tenant_id])
    return unless tenant.org_graph_people_projected?

    ActsAsTenant.with_tenant(tenant) do
      Person.find_by(id: event.data[:person_id])&.end_mcp_access_of_logins!
    end
  end
end
