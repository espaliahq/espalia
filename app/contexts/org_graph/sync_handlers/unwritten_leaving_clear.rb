# frozen_string_literal: true

# Synchronous handler: takes a person off the HRIS notice's list of leavings a
# sync couldn't write, once the Org Graph records them leaving, by whatever
# path: a sync, an admin marking them as left, or an upcoming leaving date
# whose day has come. It runs inside the transaction that writes the leaving,
# so the row goes only if the leaving commits.
#
# It only deletes, so a row already gone is no error, and it reads nothing
# that a rebuild could be holding. It first locks the tenant's hold, as a sync
# does before it records these rows and checks who has left, so a sync that
# read this person's stream before the leaving committed can't record them
# again after this delete.
#
# NEVER replayed on projection rebuild: the notice speaks for the syncs since,
# not for a leaving long past. It is subscribed, not registered in
# `Projections::Registry::REPLAYABLE`.
#
class OrgGraph::SyncHandlers::UnwrittenLeavingClear
  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonRecorded ]
  end

  # @param event [OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonRecorded]
  # @return [void]
  def call(event)
    return if event.is_a?(OrgGraph::Events::PersonRecorded) && event.data[:employment_status] != "left"

    ActsAsTenant.without_tenant do
      issues = HrisSyncIssue.where(tenant_id: event.metadata[:tenant_id])
      issues.where(kind: "leavings_held").lock.pluck(:id)
      issues.where(kind: "leaving_unwritten", person_id: event.data[:person_id]).delete_all
    end
  end
end
