# frozen_string_literal: true

# Loads and stores AssessmentCycles aggregates via RailsEventStore.
#
# Uses EventStreamNaming to build tenant-namespaced stream names.
# Injects tenant_id into event metadata automatically.
#
class AssessmentCycles::Repository
  # @param event_store [RailsEventStore::JSONClient] defaults to global config
  def initialize(event_store: Rails.configuration.event_store)
    @event_store = event_store
    @repository = Projections::GuardedRepository.new(event_store, refusal: "Assessment cycles are being rebuilt; try again in a minute.")
  end

  # Loads the assessment cycle aggregate, yields it, and stores any new events.
  #
  # Automatically injects tenant_id into event metadata from the current
  # tenant context.
  #
  # @param cycle_id [String] UUID of the cycle
  # @yield [AssessmentCycles::Aggregate] the loaded aggregate
  def with_cycle(cycle_id, &block)
    stream = EventStreamNaming.assessment_cycle_stream(cycle_id)
    tenant = ActsAsTenant.current_tenant
    raise ArgumentError, "No tenant context available" unless tenant

    in_one_transaction(tenant) { @repository.with_aggregate(AssessmentCycles::Aggregate.new, stream, &block) }
  end

  # Loads a calibration session aggregate, yields it, and stores any
  # new events. Sessions live in this bounded context but own their
  # stream — see docs/architecture/calibration-sessions.md.
  #
  # @param session_id [String] UUID of the calibration session
  # @yield [AssessmentCycles::CalibrationSessionAggregate] the loaded aggregate
  def with_calibration_session(session_id, &block)
    stream = EventStreamNaming.calibration_session_stream(session_id)
    tenant = ActsAsTenant.current_tenant
    raise ArgumentError, "No tenant context available" unless tenant

    in_one_transaction(tenant) { @repository.with_aggregate(AssessmentCycles::CalibrationSessionAggregate.new, stream, &block) }
  end

  private

  # The event store commits an append before its synchronous handlers run,
  # so without this a handler's refusal would leave the event standing
  # while the person's stream never heard of it.
  def in_one_transaction(tenant, &)
    ActiveRecord::Base.transaction { @event_store.with_metadata(tenant_id: tenant.id, &) }
  end
end
