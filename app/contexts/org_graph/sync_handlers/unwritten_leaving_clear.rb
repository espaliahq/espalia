# frozen_string_literal: true

# Synchronous handler: takes a person off the HRIS notice's list of leavings a
# sync couldn't write, once the Org Graph records them leaving, by whatever
# path: a sync, an admin marking them as left, or an upcoming leaving date
# whose day has come. It runs inside the transaction that writes the leaving,
# so the row goes only if the leaving commits.
#
# It only deletes, so a row already gone is no error, and it reads nothing
# that a rebuild could be holding. It takes no lock of its own: a sync that
# records the person while the leaving commits looks again once its rows
# commit ({Hris::BaseAdapter}). A confirmed leaving runs it while holding the
# pending confirmation, the order {HrisSyncIssue.record_leavings_held} takes too.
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
      HrisSyncIssue.where(tenant_id: event.metadata[:tenant_id], kind: "leaving_unwritten", person_id: event.data[:person_id]).delete_all
    end
  end
end
