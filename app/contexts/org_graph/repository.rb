# frozen_string_literal: true

# Loads and stores Org Graph aggregates via RailsEventStore. Refuses while a
# table its events feed rebuilds ({Projections::GuardedRepository}).
#
# Uses EventStreamNaming to build tenant-namespaced stream names.
# Injects tenant_id into event metadata automatically.
#
class OrgGraph::Repository
  STREAM_LOCK_KEY = "hashtextextended(?, 0)"
  private_constant :STREAM_LOCK_KEY
  STATUS_EVENTS = [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonJoined,
                    OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned, OrgGraph::Events::StartDateChanged ].freeze
  private_constant :STATUS_EVENTS

  # @param event_store [RailsEventStore::JSONClient] defaults to global config
  # @param structure_cache [OrgGraph::StructureCache] defaults to the process's cache
  def initialize(event_store: Rails.configuration.event_store, structure_cache: OrgGraph::StructureCache.instance)
    @event_store = event_store
    @repository = Projections::GuardedRepository.new(event_store, refusal: "The Org Graph is being rebuilt; try again in a minute.")
    @structure_cache = structure_cache
  end

  # Loads a person's aggregate, yields it, and stores any new events.
  #
  # @param person_id [String] UUID of the person
  # @param plan [OrgGraph::PlanReference, nil] stamped on every event written
  # @param cause_id [String, nil] the correlation id every event written shares
  # @param share_structure [Boolean] also share the structure stream's lock,
  #   taken first, so neither {#fact_providers} nor a unit's retirement can
  #   change before the write is stored
  # @yield [OrgGraph::PersonAggregate] the loaded aggregate
  # @raise [ArgumentError] if no tenant context is available
  def with_person(person_id, plan: nil, cause_id: nil, share_structure: false, &block)
    sharing = EventStreamNaming.org_structure_stream if share_structure
    with_locked_stream(EventStreamNaming.person_stream(person_id), cause_id, sharing:) do |stream|
      @repository.with_aggregate(OrgGraph::PersonAggregate.new, stream) do |person|
        person.within_plan(plan, &block)
      end
    end
  end

  # Each employment status a person's stream records, oldest first, with its
  # event's date: the first day employed for a joining or return, the last for
  # a leaving. The status a person was first recorded with carries a leaving
  # date, or for someone employed their start, else the event's own date, and nil for any other.
  # A leaving recorded without one holds the day before the event's own
  # date, as the history counts it left from that date. A start date correction reads as "started", with its new date.
  #
  # @param person_id [String] UUID of the person
  # @return [Array<Array(String, (Date, nil))>] [employment_status or "started", date or nil] pairs
  def employment_statuses(person_id)
    @event_store.read.stream(EventStreamNaming.person_stream(person_id)).of_type(STATUS_EVENTS).map do |event|
      data = event.data
      case event
      when OrgGraph::Events::PersonRecorded then [ data[:employment_status], recorded_status_date(data) ]
      when OrgGraph::Events::PersonLeft then [ "left", data[:effective_on].to_date ]
      when OrgGraph::Events::StartDateChanged then [ "started", data[:started_on]&.to_date ]
      else [ "employed", data[:effective_on].to_date ]
      end
    end
  end

  # Loads a person's aggregate without storing anything.
  #
  # @param person_id [String] UUID of the person
  # @return [OrgGraph::PersonAggregate]
  def load_person(person_id)
    @repository.load(OrgGraph::PersonAggregate.new, EventStreamNaming.person_stream(person_id))
  end

  # Loads the tenant's structure aggregate without storing anything.
  #
  # @return [OrgGraph::StructureAggregate]
  def load_structure
    structure_cache.load(@event_store, EventStreamNaming.org_structure_stream)
  end

  # Loads the tenant's structure aggregate, yields it, and stores any new events.
  #
  # @param plan [OrgGraph::PlanReference, nil] stamped on every event written
  # @param cause_id [String, nil] the correlation id every event written shares
  # @param one_moment [Boolean] give every event written one timestamp, so the
  #   history learns the change at once and no cutoff falls inside it
  # @yield [OrgGraph::StructureAggregate] the loaded aggregate
  # @raise [ArgumentError] if no tenant context is available
  def with_structure(plan: nil, cause_id: nil, one_moment: false, &block)
    with_locked_stream(EventStreamNaming.org_structure_stream, cause_id) do |stream|
      at_one_moment(one_moment) do
        structure = structure_cache.load(@event_store, stream)
        structure.within_plan(plan, &block)
        @repository.store(structure, stream)
      end
    end
  end

  # Who supplies each kind of person fact, as the structure stream has it. A
  # Structure rebuild empties org_fact_providers while writes go on, so a
  # missing row says nothing; a fact the stream never set is Espalia's
  # ([#172](https://github.com/espaliahq/espalia/issues/172)).
  #
  # @return [Hash{String => String}] provider by fact, for the facts ever set
  def fact_providers
    @event_store.read.stream(EventStreamNaming.org_structure_stream).of_type([ OrgGraph::Events::FactProviderSet ]).each
                .each_with_object({}) { |event, providers| providers[event.data[:fact]] = event.data[:provider] }
  end

  # Holds the write lock on a person's stream until the enclosing transaction
  # ends, as {#with_person} does, so a check made after it can't be overtaken.
  #
  # @param person_id [String] UUID of the person
  def lock_person(person_id) = lock_stream(EventStreamNaming.person_stream(person_id))

  # Holds the write lock on the tenant's structure stream, as {#with_structure}
  # does, or shares it, as a write to a person's facts or memberships does.
  # Every transaction that takes it takes it in one order: the cut-over key,
  # the settings, the structure, the tenant row, then people. A plan's lock
  # comes before the structure too. So a cut-over holding the structure
  # exclusively and waiting on the tenant's row never waits on a transaction
  # that holds that row and waits on the structure.
  # Each of them locks the row FOR NO KEY UPDATE or FOR SHARE, or updates no
  # key column, so none waits on an insert referencing the tenant, which holds
  # the row FOR KEY SHARE. The rebuild guard's try-locks never wait, so they
  # join no order.
  #
  # @param shared [Boolean]
  def lock_structure(shared: false) = lock_stream(EventStreamNaming.org_structure_stream, shared:)

  # Whether this connection holds the structure stream's lock, in either mode
  # or only exclusively. It exists to refuse a caller that never took the
  # lock, as {OrgGraph::Authorization#checking_once} and
  # {OrgGraph::Projections::PeopleColumns.fold!} do: never ask it to decide
  # whether to take one. A query that fails answers no.
  #
  # @param exclusively [Boolean]
  # @return [Boolean]
  def holds_structure_lock?(exclusively: false)
    # pg_locks shows a bigint key as two oids: classid its high 32 bits, objid
    # its low 32, objsubid 1.
    sql = <<~SQL.squish
      WITH stream AS (SELECT #{stream_lock_key(EventStreamNaming.org_structure_stream)} AS key)
      SELECT EXISTS (
        SELECT 1 FROM pg_locks, stream
        WHERE locktype = 'advisory' AND pid = pg_backend_pid() AND granted AND objsubid = 1
          #{"AND mode = 'ExclusiveLock'" if exclusively}
          AND classid::bigint = (stream.key >> 32) & 4294967295 AND objid::bigint = stream.key & 4294967295
      )
    SQL
    ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_value(sql) } == true
  rescue ActiveRecord::ActiveRecordError
    false
  end

  private

  def recorded_status_date(data)
    return data[:left_on].to_date if data[:left_on]

    case data[:employment_status]
    when "left" then data[:effective_on]&.to_date&.-(1)
    when "employed" then (data[:started_on] || data[:effective_on])&.to_date
    end
  end

  attr_reader :structure_cache

  # The stream's expected version catches a write only between load and store,
  # so a caller that checks a read model first needs this lock to hold. The
  # transaction also holds the sync handlers the write sets off, since RES
  # commits the events before its subscribers run.
  # A shared lock lets writes to many people read one stream at once, and
  # comes first, as the structure's always does.
  def with_locked_stream(stream, cause_id, sharing: nil)
    with_tenant_metadata(cause_id) do
      ActiveRecord::Base.transaction do
        lock_stream(sharing, shared: true) if sharing
        lock_stream(stream)
        yield stream
      end
    end
  end

  # RES reads its clock once per event unless the metadata names a time. The
  # time is read once the lock is held, so the stream's timestamps still rise.
  def at_one_moment(one_moment, &)
    return yield unless one_moment

    @event_store.with_metadata({ timestamp: Time.now.utc.round(RubyEventStore::TIMESTAMP_PRECISION) }, &)
  end

  def lock_stream(stream, shared: false)
    lock = shared ? "pg_advisory_xact_lock_shared" : "pg_advisory_xact_lock"
    ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([ "SELECT #{lock}(#{STREAM_LOCK_KEY})", stream ]))
  end

  def stream_lock_key(stream) = ActiveRecord::Base.sanitize_sql_array([ STREAM_LOCK_KEY, stream ])

  # A cause replaces the request's correlation id, so every event one plan
  # approval writes, a sync handler's included, reads as one change.
  def with_tenant_metadata(cause_id, &block)
    tenant = ActsAsTenant.current_tenant
    raise ArgumentError, "No tenant context available" unless tenant

    @event_store.with_metadata({ tenant_id: tenant.id, correlation_id: cause_id.presence }.compact, &block)
  end
end
