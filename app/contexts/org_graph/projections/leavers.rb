# frozen_string_literal: true

# Synchronous projection of who has left and when, from the person streams.
#
# Writes `org_leavers`, and nothing else writes it. The leaving date is the
# latest `PersonLeft`'s, so a corrected date replaces the first, except while
# a return stays withdrawn: then it is the day before the absence History
# folds, which runs from the leaving the return followed. For a person
# the provider stopped returning, that is the day the sync noticed. A person
# first recorded as a leaver with no date left on the day they were recorded.
# A person forgotten drops off, so they are never due twice.
#
class OrgGraph::Projections::Leavers
  # Stable identifier used as the natural key in `projection_versions.name`.
  PROJECTION_NAME = "org_graph/leavers"

  # Bump when `reset!` or any handler would write different state from the
  # same event payload than before.
  # 2: a leaving that withdraws a return takes the date History's absence starts from.
  CODE_VERSION = 2

  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned,
      OrgGraph::Events::PersonForgotten ]
  end

  # Truncates every read model this projection writes, scoped to one tenant.
  #
  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) { OrgLeaver.where(tenant_id: tenant.id).delete_all }
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) do
      data = event.data
      case event
      when OrgGraph::Events::PersonRecorded
        left(data, data[:left_on] || data[:effective_on]) if data[:employment_status] == "left"
      when OrgGraph::Events::PersonLeft then left(data, withdrawn_absence_left_on(event) || data[:effective_on])
      when OrgGraph::Events::PersonReturned, OrgGraph::Events::PersonForgotten then dropped(data)
      end
    end
  end

  private

  def left(data, left_on)
    OrgLeaver.find_or_initialize_by(person_id: data[:person_id]).update!(left_on: left_on)
  end

  # Read up to this event, so a rebuild folds what the live handler did.
  def withdrawn_absence_left_on(event)
    events = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(event.data[:person_id]))
                  .of_type(OrgGraph::Projections::History::STATUS_EVENTS).to_a
    at = events.index { it.event_id == event.event_id } or return
    events = events.take(at + 1)
    return unless events.any?(OrgGraph::Events::PersonReturned)

    from, status = OrgGraph::Projections::History.employment_status(events).last
    from - 1 if status == "left" && from && from <= event.data[:effective_on].to_date
  end

  def dropped(data)
    OrgLeaver.where(person_id: data[:person_id]).delete_all
  end
end
