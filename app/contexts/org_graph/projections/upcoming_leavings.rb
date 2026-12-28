# frozen_string_literal: true

# Synchronous projection of the leaving dates the person streams hold for a
# later day ({OrgGraph::Events::UpcomingLeavingDateRecorded}).
#
# Writes `org_upcoming_leavings`, and nothing else writes it. Any event that
# settles an upcoming date in the aggregate removes the row: a leaving, a return, a
# drop or forgetting the person.
#
class OrgGraph::Projections::UpcomingLeavings
  # Stable identifier used as the natural key in `projection_versions.name`.
  PROJECTION_NAME = "org_graph/upcoming_leavings"

  # Bump when `reset!` or any handler would write different state from the
  # same event payload than before.
  CODE_VERSION = 1

  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::UpcomingLeavingDateRecorded, OrgGraph::Events::UpcomingLeavingDateDropped, OrgGraph::Events::PersonLeft,
      OrgGraph::Events::PersonReturned, OrgGraph::Events::PersonForgotten ]
  end

  # Truncates every read model this projection writes, scoped to one tenant.
  #
  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) { OrgUpcomingLeaving.where(tenant_id: tenant.id).delete_all }
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) do
      data = event.data
      if event.is_a?(OrgGraph::Events::UpcomingLeavingDateRecorded)
        OrgUpcomingLeaving.find_or_initialize_by(person_id: data[:person_id])
                      .update!(left_on: data[:left_on], upcoming_since: data[:upcoming_since] || data[:effective_on], provider: data[:provider])
      else
        OrgUpcomingLeaving.where(person_id: data[:person_id]).delete_all
      end
    end
  end
end
