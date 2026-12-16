# frozen_string_literal: true

# Keeps, in this process, the structure aggregate each tenant last loaded, so a
# load replays only the events written since rather than the whole stream
# ([#506](https://github.com/espaliahq/espalia/issues/506)). Nothing is stored
# outside the process: a restart empties it.
#
# An entry holds Marshal bytes, the stream position they reflect and the id of
# the event at that position. A load checks, in the caller's own transaction,
# that the event still sits at that position. That one check covers a write
# rolled back and a write another transaction can't see yet: either, and the
# load drops the entry and replays in full. A load in a REPEATABLE READ or
# SERIALIZABLE snapshot replays without dropping, as an entry newer than its
# snapshot fails the check too. The check sees only where that event sits, so
# make any change but an append with the cache off
# (ORG_GRAPH_STRUCTURE_CACHE=off), as docs/architecture/event-store.md says.
#
# Each caller gets its own aggregate, loaded from the bytes, so a caller that
# changes its copy never changes the entry.
#
# An aggregate it can't keep, too big or not dumpable, is remembered at its
# version, so loads skip the dump, and report a failed one once, until the
# stream moves on.
class OrgGraph::StructureCache
  Entry = Data.define(:bytes, :version, :event_id)

  # What a load meets when the entry's event is gone or can't be seen: a
  # reason to replay, not a fault.
  GONE = [ RubyEventStore::EventNotFound, RubyEventStore::EventNotFoundInStream ].freeze
  private_constant :GONE

  INSTANCE_LOCK = Mutex.new
  private_constant :INSTANCE_LOCK

  # @return [OrgGraph::StructureCache] the process's cache, configured from
  #   `config.x.org_graph_structure_cache`
  def self.instance
    @instance || INSTANCE_LOCK.synchronize { @instance ||= new(**Rails.configuration.x.org_graph_structure_cache) }
  end

  # Empties the process's cache, as every test does before it runs.
  def self.clear = @instance&.clear

  # @param enabled [Boolean] false replays every load in full
  # @param max_tenants [Integer] entries kept, the least recently loaded dropped first
  # @param max_entry_bytes [Integer] an aggregate bigger than this is never kept
  def initialize(enabled:, max_tenants:, max_entry_bytes:)
    @enabled = enabled
    @max_tenants = max_tenants
    @max_entry_bytes = max_entry_bytes
    @entries = {}
    @unkept = {}
    @mutex = Mutex.new
  end

  # Loads the structure aggregate from `stream`, from the entry and the events
  # since when it can, by a full replay otherwise.
  #
  # @param event_store [RailsEventStore::JSONClient]
  # @param stream [String] the tenant's structure stream
  # @return [OrgGraph::StructureAggregate] at the stream's version, with nothing unpublished
  def load(event_store, stream)
    return replay(event_store, stream).first unless @enabled

    entry = @mutex.synchronize { touch(stream) }
    aggregate, fault = entry && from_entry(event_store, stream, entry)
    aggregate || replay_after(fault, event_store, stream)
  end

  # Drops every entry, and forgets every aggregate it couldn't keep.
  def clear = @mutex.synchronize { [ @entries, @unkept ].each(&:clear) }

  # @param stream [String]
  # @return [Integer, nil] the version the entry for `stream` holds, if any
  def version_for(stream) = @mutex.synchronize { @entries[stream]&.version }

  private

  def from_entry(event_store, stream, entry)
    return unseen(stream, entry) unless event_store.position_in_stream(entry.event_id, stream) == entry.version

    # These bytes are only ever this process's own dump of an aggregate it
    # loaded (#keep). Never let them come from a store, a request or the database.
    aggregate = Marshal.load(entry.bytes) # rubocop:disable Security/MarshalLoad -- bytes this process dumped
    aggregate.version = entry.version
    last_id = entry.event_id
    event_store.read.stream(stream).from(entry.event_id).each do |event|
      aggregate.apply(event)
      last_id = event.event_id
    end
    tail = aggregate.unpublished_events.count
    aggregate.version = entry.version + tail
    keep(stream, aggregate, last_id) if tail.positive?
    [ aggregate, nil ]
  rescue ActiveRecord::ActiveRecordError
    raise # A replay in a transaction the database has failed would hide it behind InFailedSqlTransaction.
  rescue StandardError => e
    return unseen(stream, entry) if GONE.any? { e.is_a?(it) }

    drop(stream, entry)
    [ nil, e ]
  end

  # Reports the entry's fault, unless the replay fails the same way: the
  # caller then reports that one, and a second report would be the same fault.
  def replay_after(fault, event_store, stream)
    aggregate = replay_and_keep(event_store, stream)
    Rails.error.report(fault, handled: true) if fault
    aggregate
  rescue StandardError => e
    Rails.error.report(fault, handled: true) if fault && !(e.class == fault.class && e.message == fault.message)
    raise
  end

  # An entry this load can't see is dropped, unless the load reads an older
  # snapshot, where a newer entry would look the same.
  def unseen(stream, entry)
    snapshot? ? nil : drop(stream, entry)
  end

  SNAPSHOT_ISOLATIONS = [ "repeatable read", "serializable" ].freeze
  private_constant :SNAPSHOT_ISOLATIONS

  def snapshot?
    connection = ActiveRecord::Base.connection
    connection.transaction_open? && SNAPSHOT_ISOLATIONS.include?(connection.select_value("SHOW transaction_isolation"))
  end

  def replay_and_keep(event_store, stream)
    aggregate, last_id = replay(event_store, stream)
    keep(stream, aggregate, last_id) if last_id
    aggregate
  end

  # AggregateRoot::Repository#load, keeping the last event's id as it goes.
  def replay(event_store, stream)
    aggregate = OrgGraph::StructureAggregate.new
    last_id = nil
    event_store.read.stream(stream).each do |event|
      aggregate.apply(event)
      last_id = event.event_id
    end
    aggregate.version = aggregate.unpublished_events.count - 1
    [ aggregate, last_id ]
  end

  # Dumped before the caller sees the aggregate, so nothing it does reaches the entry.
  def keep(stream, aggregate, last_id)
    unkept_at = @mutex.synchronize { @unkept[stream] }
    return if unkept_at && unkept_at >= aggregate.version

    bytes = dump(aggregate)
    return unkept(stream, aggregate.version) if bytes.nil? || bytes.bytesize > @max_entry_bytes

    entry = Entry.new(bytes:, version: aggregate.version, event_id: last_id)
    @mutex.synchronize do
      held = @entries[stream]
      next if held && held.version >= entry.version

      @unkept.delete(stream)
      @entries.delete(stream)
      @entries[stream] = entry
      @entries.shift while @entries.size > @max_tenants
    end
  end

  def unkept(stream, version)
    @mutex.synchronize do
      @unkept[stream] = [ @unkept.delete(stream), version ].compact.max
      @unkept.shift while @unkept.size > @max_tenants
    end
  end

  def dump(aggregate)
    Marshal.dump(aggregate)
  rescue TypeError => e
    Rails.error.report(e, handled: true)
    nil
  end

  # Drops the entry only if the slot still holds it, so a newer one another
  # thread kept meanwhile survives. Returns nil, for a full replay.
  def drop(stream, entry)
    @mutex.synchronize { @entries.delete(stream) if @entries[stream].equal?(entry) }
    nil
  end

  def touch(stream)
    entry = @entries.delete(stream)
    @entries[stream] = entry if entry
  end
end
