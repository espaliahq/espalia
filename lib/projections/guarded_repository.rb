# frozen_string_literal: true

# An AggregateRoot::Repository that stores new events only while no
# projection that reads them rebuilds ({Projections::RebuildReaders}).
#
# The shared locks it takes last until the transaction around the store
# ends, or until the store and its synchronous handlers return when there is
# none, so a rebuild can't begin between the check and the commit. A rebuild
# takes its lock before it reads, so it either waits for the write or the
# write refuses having stored nothing.
class Projections::GuardedRepository
  # @param event_store [RailsEventStore::Client]
  # @param refusal [String] what a refused write tells the person
  def initialize(event_store, refusal:)
    @repository = AggregateRoot::Repository.new(event_store)
    @refusal = refusal
  end

  # @param aggregate [AggregateRoot]
  # @param stream_name [String]
  # @return [AggregateRoot]
  def load(aggregate, stream_name)
    @repository.load(aggregate, stream_name)
  end

  # @param aggregate [AggregateRoot]
  # @param stream_name [String]
  # @raise [ProjectionVersion::Rebuilding] while a projection reading the events rebuilds
  def store(aggregate, stream_name)
    readers = Projections::RebuildReaders.for(aggregate.unpublished_events)
    ProjectionVersion.unless_rebuilding(*readers, message: @refusal) { @repository.store(aggregate, stream_name) }
  end

  # @param aggregate [AggregateRoot]
  # @param stream_name [String]
  # @yieldparam aggregate [AggregateRoot] as loaded
  # @raise [ProjectionVersion::Rebuilding] while a projection reading its new events rebuilds
  def with_aggregate(aggregate, stream_name)
    yield load(aggregate, stream_name)
    store(aggregate, stream_name)
  end
end
