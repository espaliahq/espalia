# frozen_string_literal: true

# Rebuilds and replays a projection's read models from the event store.
#
# Replay uses RailsEventStore's canonical primitive:
# `event_store.read.of_type(handled_events).in_batches(N).each` — the same
# pattern `RubyEventStore::Projection#run` uses internally. It reads events of
# the projection's handled types across all streams in global insertion
# order and filters per tenant via `event.metadata[:tenant_id]`.
#
# Calls `projection.call(event)` directly on a fresh projection instance.
# Does NOT publish events through the event store — live subscribers do not
# double-fire, and the excluded sync command-dispatching handlers
# (`PersonEnrollmentSync`, `AutoEnrollNewAssignments`) remain quiescent.
#
# Wraps replay in `ActsAsTenant.with_tenant` so projection `call` methods that
# write to acts_as_tenant-scoped read models pick the right tenant.
#
module Projections::Replayer
  BATCH_SIZE = 1_000
  REPLAY_MODE_KEY = :projections_replayer_replay_mode
  EVENT_STORE_KEY = :projections_replayer_event_store

  # How {.rebuild} rebuilds each projection that doesn't take the default,
  # one transaction per projection and tenant, in which readers see the old
  # rows until the new ones commit. A projection added later gets the default.
  EXCEPTIONS = {
    # Each reset writes the end state in a short transaction of its own,
    # under its stream's lock, and its replay writes nothing. One
    # transaction around it would hold that lock, and so every write to the
    # stream, until a long replay ends.
    "org_graph/people_columns" => :own_reset,
    "account_grants/account_flags" => :own_reset,
    "tenant_settings/retention" => :own_reset,
    "tenant_planning_inputs/tables" => :own_reset,
    # Too large for one transaction per tenant. Each aggregate stream resets
    # and replays in its own, under a lock that writes to the stream share.
    # Then each stream's rows no event backs go, under the same lock.
    "person_development/current_assessment" => :per_stream,
    "frameworks/published_state" => :per_stream
  }.freeze

  # True while a replay is in progress on the current thread. Projection
  # handlers MUST check this and suppress side effects beyond read-model
  # writes (e.g. Turbo Stream broadcasts, ActionCable, job enqueuing).
  #
  # See `docs/guidelines/event-sourcing.md` for the rule.
  def self.replay_mode?
    Thread.current[REPLAY_MODE_KEY] == true
  end

  # The event store a replay on the current thread reads, or the app's own
  # outside one. A projection that reads a stream while it folds reads it
  # here, so a replay from another store folds that store's events.
  #
  # @return [RailsEventStore::Client]
  def self.event_store
    Thread.current[EVENT_STORE_KEY] || Rails.configuration.event_store
  end

  # Whether {.event_store} is the app's own, whose tables a projection may query directly.
  #
  # @return [Boolean]
  def self.app_store?
    event_store.equal?(Rails.configuration.event_store)
  end

  # Resets and replays one projection for one tenant, as {EXCEPTIONS} says.
  # Call it holding the projection's {ProjectionVersion.with_operation_lock}.
  # Stops at the first failure: every transaction already committed keeps
  # its new rows, the rest their old.
  #
  # @param projection_class [Class] responds to `.handled_events` and `.reset!`
  # @param tenant [Tenant]
  # @param event_store [RailsEventStore::Client]
  # @return [Integer] events applied
  # @raise [ProjectionVersion::LockUnavailable] when a stream stays locked
  def self.rebuild(projection_class:, tenant:, event_store: Rails.configuration.event_store)
    case EXCEPTIONS[projection_class::PROJECTION_NAME]
    when :own_reset
      with_event_store(event_store) { projection_class.reset!(tenant:) }
      replay(projection_class:, tenant:, event_store:)
    when :per_stream
      rebuild_each_stream(projection_class, tenant, event_store)
    else
      ActiveRecord::Base.transaction do
        projection_class.reset!(tenant:)
        replay(projection_class:, tenant:, event_store:)
      end
    end
  end

  # Replays every event the projection class handles for one tenant.
  #
  # @param projection_class [Class] must respond to `.handled_events`
  # @param tenant [Tenant] tenant whose events to replay
  # @param event_store [RailsEventStore::Client] defaults to global config
  # @return [Integer] events applied
  def self.replay(projection_class:, tenant:, event_store: Rails.configuration.event_store)
    projection = projection_class.new
    handled_events = projection_class.handled_events
    return 0 if handled_events.empty?

    applied = 0
    tenant_id_str = tenant.id.to_s

    with_replay_mode(event_store:) do
      ActsAsTenant.with_tenant(tenant) do
        # `.in_batches(N).each` reads in batches under the hood but yields
        # one event at a time. We can't use `.each_batch` and re-iterate
        # because tenant filtering happens per-event anyway.
        event_store.read.of_type(handled_events).in_batches(BATCH_SIZE).each do |event|
          next unless event.metadata[:tenant_id].to_s == tenant_id_str

          projection.call(event)
          applied += 1
        end
      end
    end

    applied
  end

  # The aggregate stream a per-stream projection's events live in, derived
  # from their context: `PersonDevelopment` events live in the stream
  # {EventStreamNaming.person_development_stream} names. Returns the naming
  # method and a pattern that reads its ids back out of a stream's name.
  #
  # @param projection_class [Class]
  # @param tenant [Tenant]
  # @return [Array(Method, Regexp)]
  # @raise [ArgumentError] when its events come from more than one context,
  #   or the context names no stream
  def self.stream_naming(projection_class, tenant)
    naming, sample = stream_sample(projection_class, tenant)
    pattern = sample.split(PLACEHOLDER).each_with_index
                    .map { |part, i| i.odd? ? "(?<#{part}>[0-9a-f-]{36})" : Regexp.escape(part) }.join
    [ naming, /\A#{pattern}\z/ ]
  end

  # SQL that is true when a stream named from +ids+ holds an event the
  # projection handles. Each id maps to a column naming it, or to +:any+.
  # Each +data+ key maps to a column the event's data must match. It reads
  # the tenant's events once, however many rows it is checked against.
  #
  # @param projection_class [Class]
  # @param tenant [Tenant]
  # @param ids [Hash{Symbol => String, :any}]
  # @param data [Hash{Symbol => String}]
  # @return [String]
  def self.backed_sql(projection_class, tenant, ids:, data: {})
    connection = ActiveRecord::Base.connection
    _, sample = stream_sample(projection_class, tenant)
    parts = sample.split(PLACEHOLDER)
    pattern = parts.each_with_index.map { |part, i| i.odd? ? "([0-9a-f-]{36})" : Regexp.escape(part) }.join
    names = parts.select.with_index { |_, i| i.odd? }.map(&:to_sym)
    matched = names.each_with_index.reject { |name, _| ids.fetch(name) == :any }
    columns = matched.map { |name, _| "#{ids.fetch(name)}::text" } + data.values.map { "#{it}::text" }
    values = matched.map { |_, i| "(regexp_match(streams.stream, #{connection.quote("^#{pattern}$")}))[#{i + 1}]" } +
             data.keys.map { "convert_from(events.data, 'UTF8')::jsonb ->> #{connection.quote(it.to_s)}" }
    present = data.keys.map { " AND convert_from(events.data, 'UTF8')::jsonb ->> #{connection.quote(it.to_s)} IS NOT NULL" }
    types = projection_class.handled_events.map { connection.quote(it.name) }.join(", ")
    <<~SQL.squish
      (#{columns.join(', ')}) IN (SELECT #{values.join(', ')} FROM event_store_events_in_streams streams
      JOIN event_store_events events ON events.event_id = streams.event_id
      WHERE streams.stream LIKE #{connection.quote("tenant-#{tenant.id}/%")} AND streams.stream ~ #{connection.quote("^#{pattern}$")}
      AND events.event_type IN (#{types})#{present.join})
    SQL
  end

  PLACEHOLDER = /\u0000(\w+)\u0000/
  private_constant :PLACEHOLDER

  def self.stream_sample(projection_class, tenant)
    contexts = projection_class.handled_events.map { it.name.split("::").first }.uniq
    raise ArgumentError, "#{projection_class} handles events of #{contexts.join(', ')}; one context only" unless contexts.one?

    naming = EventStreamNaming.method("#{contexts.first.underscore.singularize}_stream")
    ids = naming.parameters.filter_map { |type, name| name if type == :req }
    [ naming, naming.call(*ids.map { "\u0000#{it}\u0000" }, tenant:) ]
  end
  private_class_method :stream_sample

  # @api private
  # @param event_store [RailsEventStore::Client] what {.event_store} returns until the block ends
  def self.with_replay_mode(event_store: Rails.configuration.event_store, &)
    previous = Thread.current[REPLAY_MODE_KEY]
    Thread.current[REPLAY_MODE_KEY] = true
    with_event_store(event_store, &)
  ensure
    Thread.current[REPLAY_MODE_KEY] = previous
  end

  # Without replay mode, since an own reset is what writes.
  #
  # @api private
  # @param event_store [RailsEventStore::Client] what {.event_store} returns until the block ends
  def self.with_event_store(event_store)
    previous = Thread.current[EVENT_STORE_KEY]
    Thread.current[EVENT_STORE_KEY] = event_store
    yield
  ensure
    Thread.current[EVENT_STORE_KEY] = previous
  end

  def self.rebuild_each_stream(projection_class, tenant, event_store)
    stray = events_outside_streams(projection_class, tenant)
    if stray.positive?
      raise ArgumentError, "#{stray} #{projection_class::PROJECTION_NAME} events of tenant #{tenant.id} sit outside " \
                           "the streams it rebuilds one at a time. Nothing was reset."
    end

    projection = projection_class.new
    streams(projection_class, tenant).sum do |stream, ids|
      ActiveRecord::Base.transaction do
        ProjectionVersion.lock_stream_for_rebuild!(stream, name: projection_class::PROJECTION_NAME, tenant:)
        events = event_store.read.stream(stream).of_type(projection_class.handled_events).to_a
        projection_class.reset_stream!(tenant:, **ids, events:)
        with_replay_mode(event_store:) { ActsAsTenant.with_tenant(tenant) { events.each { projection.call(it) } } }
        events.size
      end
    end.tap { reset_unbacked_streams(projection_class, tenant, event_store) }
  end
  private_class_method :rebuild_each_stream

  # Deletes the rows no stream's events back, one stream at a time under its
  # lock, so a write to the stream either commits first and backs them or
  # waits until the delete ends.
  def self.reset_unbacked_streams(projection_class, tenant, event_store)
    naming, = stream_naming(projection_class, tenant)
    params = naming.parameters.filter_map { |type, name| name if type == :req }
    projection_class.unbacked_streams(tenant:, event_store:).each do |ids|
      stream = naming.call(*ids.values_at(*params), tenant:)
      ActiveRecord::Base.transaction do
        ProjectionVersion.lock_stream_for_rebuild!(stream, name: projection_class::PROJECTION_NAME, tenant:)
        projection_class.reset_unbacked!(tenant:, **ids)
      end
    end
  end
  private_class_method :reset_unbacked_streams

  # How many of the tenant's events the projection handles sit in no stream
  # named as {.stream_naming} derives, so a per-stream rebuild would miss them.
  #
  # @param projection_class [Class]
  # @param tenant [Tenant]
  # @return [Integer]
  def self.events_outside_streams(projection_class, tenant)
    _, sample = stream_sample(projection_class, tenant)
    pattern = sample.split(PLACEHOLDER).each_with_index.map { |part, i| i.odd? ? "[0-9a-f-]{36}" : Regexp.escape(part) }.join
    sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL, "tenant-#{tenant.id}/%", projection_class.handled_events.map(&:name), "^#{pattern}$" ])
      SELECT count(*) FROM (
        SELECT 1 FROM event_store_events_in_streams streams
        JOIN event_store_events events ON events.event_id = streams.event_id
        WHERE streams.stream LIKE ? AND events.event_type IN (?)
        GROUP BY streams.event_id
        HAVING NOT bool_or(streams.stream ~ ?)
      ) stray
    SQL
    ActiveRecord::Base.connection.select_value(sql)
  end

  # Every stream of the tenant named as {.stream_naming} derives that holds
  # an event the projection handles, with the ids its name carries.
  #
  # @return [Array<Array(String, Hash{Symbol => String})>]
  def self.streams(projection_class, tenant)
    _, pattern = stream_naming(projection_class, tenant)
    prefix = "tenant-#{tenant.id}/"
    sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL, "#{prefix}%", projection_class.handled_events.map(&:name) ])
      SELECT DISTINCT streams.stream FROM event_store_events_in_streams streams
      JOIN event_store_events events ON events.event_id = streams.event_id
      WHERE streams.stream LIKE ? AND events.event_type IN (?)
      ORDER BY streams.stream
    SQL
    ActiveRecord::Base.connection.select_values(sql).filter_map do |stream|
      match = pattern.match(stream)
      [ stream, match.named_captures.transform_keys(&:to_sym) ] if match
    end
  end
  private_class_method :streams
end
