# frozen_string_literal: true

# Synchronous projection of the leaving dates the person streams hold for a
# later day ({OrgGraph::Events::LeavingDateHeld}).
#
# Writes `org_held_leavings`, and nothing else writes it. Any event that
# settles a hold in the aggregate removes the row: a leaving, a return, a
# drop or forgetting the person.
#
class OrgGraph::Projections::HeldLeavings
  # Stable identifier used as the natural key in `projection_versions.name`.
  PROJECTION_NAME = "org_graph/held_leavings"

  # Bump when `reset!` or any handler would write different state from the
  # same event payload than before.
  CODE_VERSION = 1

  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::LeavingDateHeld, OrgGraph::Events::HeldLeavingDateDropped, OrgGraph::Events::PersonLeft,
      OrgGraph::Events::PersonReturned, OrgGraph::Events::PersonForgotten ]
  end

  # Truncates every read model this projection writes, scoped to one tenant.
  #
  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) { OrgHeldLeaving.where(tenant_id: tenant.id).delete_all }
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) do
      data = event.data
      if event.is_a?(OrgGraph::Events::LeavingDateHeld)
        OrgHeldLeaving.find_or_initialize_by(person_id: data[:person_id])
                      .update!(left_on: data[:left_on], held_on: data[:effective_on], provider: data[:provider])
      else
        OrgHeldLeaving.where(person_id: data[:person_id]).delete_all
      end
    end
  end
end
