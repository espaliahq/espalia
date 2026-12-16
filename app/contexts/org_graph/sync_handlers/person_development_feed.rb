# frozen_string_literal: true

# Synchronous handler: once a tenant is fed from the Org Graph, each change
# to a person's title, level, manager or employment reconciles their Person
# Development stream through {OrgGraph::PersonDevelopmentFeed}.
#
# Each reconcile runs in a savepoint, so a command the domain refuses rolls
# back alone and never fails the write that triggered it. The refusal is
# logged and counted under `errors`. A refusal while a projection rebuilds is
# counted under `retried` instead, and
# {OrgGraph::PersonDevelopmentReconcileJob} takes the person up once the
# write commits.
#
# NEVER replayed on projection rebuild: it dispatches person commands. It is
# subscribed, not registered in `Projections::Registry::REPLAYABLE`.
#
class OrgGraph::SyncHandlers::PersonDevelopmentFeed
  TALLY_KEY = :org_graph_person_development_feed_tally

  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::TitleChanged, OrgGraph::Events::LevelChanged,
      OrgGraph::Events::ManagerChanged, OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]
  end

  # Counts what the handler does while the block runs, on this thread.
  #
  # @yield
  # @return [Hash{Symbol => Integer}] a count for each kind in
  #   {OrgGraph::PersonDevelopmentFeed::KINDS} that happened, `retried` and `errors`
  def self.tally
    previous = Thread.current[TALLY_KEY]
    counts = Thread.current[TALLY_KEY] = Hash.new(0)
    yield
    counts.to_h
  ensure
    Thread.current[TALLY_KEY] = previous
  end

  # @param changes [Array<Symbol>]
  def self.count(changes)
    counts = Thread.current[TALLY_KEY] or return
    changes.each { counts[it] += 1 }
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    tenant = Tenant.find(event.metadata[:tenant_id])
    return unless tenant.person_development_fed?

    person_id = event.data[:person_id]
    ActsAsTenant.with_tenant(tenant) do
      with_provenance do
        changes = ActiveRecord::Base.transaction(requires_new: true) do
          OrgGraph::PersonDevelopmentFeed.new(tenant).reconcile(person_id)
        end
        self.class.count(changes)
      end
    end
  rescue ProjectionVersion::Rebuilding
    retry_later(tenant, person_id, event.metadata[:correlation_id])
  rescue => e
    Rails.error.report(e, handled: true, severity: :warning, context: { tenant_id: event.metadata[:tenant_id], person_id: })
    self.class.count([ :errors ])
  end

  private

  def retry_later(tenant, person_id, correlation_id)
    self.class.count([ :retried ])
    ActiveRecord.after_all_transactions_commit do
      Rails.error.handle(context: { tenant_id: tenant.id, person_id: }) do
        OrgGraph::PersonDevelopmentReconcileJob.perform_later(tenant, person_id, correlation_id:) do |job|
          raise job.enqueue_error if job.enqueue_error
        end
      end
    end
  end

  def with_provenance(&)
    return AuditMetadata.wrap_event_store(&) if AuditMetadata.current.any?

    AuditMetadata.with(acting_via: :system) { AuditMetadata.wrap_event_store(&) }
  end
end
