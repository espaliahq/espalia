# frozen_string_literal: true

# Synchronous projection of the operational columns of `people` from the
# person streams: `job_title`, `manager_id` and `status`.
#
# Writes only those columns, and only for a tenant cut over to the Org Graph
# ({Tenant#org_graph_people_projected?}). Until then this projection writes
# nothing, and the HRIS sync refuses to run. The identifier columns, and the
# framework mapping the sync derives, stay with the sync.
#
# A title or manager dated before one the stream already holds fills in
# history only, so the columns keep the later one, as history does.
#
class OrgGraph::Projections::PeopleColumns
  # Stable identifier used as the natural key in `projection_versions.name`.
  PROJECTION_NAME = "org_graph/people_columns"

  # Bump when `reset!` or any handler would write different state from the
  # same event payload than before.
  CODE_VERSION = 2

  COLUMNS = %w[job_title manager_id status].freeze

  STATUS = { "pending" => "active", "employed" => "active", "left" => "inactive" }.freeze
  private_constant :STATUS

  # The employment status a `people.status` (or a provider's active flag,
  # mapped the same way) stands for.
  #
  # @param status [String] "active" or "inactive"
  # @return [String] "employed" or "left"
  def self.employment_status(status)
    status == "inactive" ? "left" : "employed"
  end

  # The people whose stream holds their `PersonRecorded`. The HRIS sync asks on every run, so the app's store answers
  # in one query on its tables. Any other store, as a replay from one gives, walks every tenant's `PersonRecorded`,
  # one per person, and keeps those of the event's own tenant.
  #
  # @param tenant [Tenant]
  # @return [Array<String>] person ids
  def self.recorded_person_ids(tenant)
    event_store = Projections::Replayer.event_store
    return recorded_in(event_store, tenant) unless event_store.equal?(Rails.configuration.event_store)

    prefix = EventStreamNaming.person_stream("", tenant:)
    sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL, "#{prefix}%", OrgGraph::Events::PersonRecorded.name ])
      SELECT DISTINCT streams.stream FROM event_store_events_in_streams streams
      JOIN event_store_events events ON events.event_id = streams.event_id
      WHERE streams.stream LIKE ? AND events.event_type = ?
    SQL
    ActiveRecord::Base.connection.select_values(sql).map { it.delete_prefix(prefix) }
  end

  def self.recorded_in(event_store, tenant)
    tenant_id = tenant.id.to_s
    event_store.read.of_type([ OrgGraph::Events::PersonRecorded ]).in_batches(Projections::Replayer::BATCH_SIZE).each
               .each_with_object(Set.new) { |event, ids| ids << event.data[:person_id] if event.metadata[:tenant_id].to_s == tenant_id }.to_a
  end
  private_class_method :recorded_in

  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::TitleChanged, OrgGraph::Events::ManagerChanged,
      OrgGraph::Events::PersonJoined, OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]
  end

  # How {.fold!} keeps a write to a person's stream from landing between the
  # read and the write. Every such write shares the structure's lock before
  # it takes the person's.
  # - `:each_person` shares the structure's lock, then takes the person's, in
  #   a short transaction per person, releasing both as it goes.
  # - `:structure_held` takes none: the caller holds the structure's lock
  #   exclusively until it commits.
  LOCKS = %i[each_person structure_held].freeze

  # @param tenant [Tenant]
  def self.reset!(tenant:) = fold!(tenant:, lock: :each_person)

  # Writes each recorded person of a cut-over tenant the columns their stream
  # ends on. A replay then has nothing to write, so no one passes through an
  # earlier state: a leaver never reads as active. Leaves anyone without a
  # stream, a tenant not cut over, and `forgotten_at`, alone.
  #
  # @param tenant [Tenant]
  # @param lock [Symbol] one of {LOCKS}
  # @raise [ArgumentError] when the lock is not one of {LOCKS}, or is
  #   `:structure_held` and the caller doesn't hold the structure's lock exclusively
  def self.fold!(tenant:, lock:)
    raise ArgumentError, "lock must be one of #{LOCKS.join(', ')}" unless LOCKS.include?(lock)

    ActsAsTenant.with_tenant(tenant) do
      if lock == :structure_held && !OrgGraph::Repository.new.holds_structure_lock?(exclusively: true)
        raise ArgumentError, "a fold locking structure_held needs the caller to hold the structure's lock exclusively"
      end
      next unless tenant.reload.org_graph_people_projected?

      projection = new
      recorded_person_ids(tenant).sort.each { projection.send(:rewrite, it, lock:) }
    end
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    # The reset already wrote where each stream ends. Replaying its events
    # again would pass through earlier states a stopped replay could leave.
    return if Projections::Replayer.replay_mode?

    tenant = ActsAsTenant.current_tenant
    tenant = Tenant.find(event.metadata[:tenant_id]) unless tenant&.id == event.metadata[:tenant_id]
    # Read the flag from the database: a request's tenant may predate a cut-over.
    return unless Tenant.where(id: tenant.id).where.not(org_graph_people_projected_at: nil).exists?

    ActsAsTenant.with_tenant(tenant) do
      columns = columns(event)
      Person.where(id: event.data[:person_id]).update_all(columns.merge(updated_at: Time.current)) if columns.any?
    end
  end

  private

  # Folds the person's stream through the handlers' own {#columns} and writes
  # the result in one statement.
  def rewrite(person_id, lock:)
    ActiveRecord::Base.transaction do
      if lock == :each_person
        repository = OrgGraph::Repository.new
        repository.lock_structure(shared: true)
        repository.lock_person(person_id)
      end

      latest = {}
      folded = Projections::Replayer.event_store.read.stream(EventStreamNaming.person_stream(person_id))
                    .of_type(self.class.handled_events).each.reduce({}) do |held, event|
        held.merge(columns(event, latest)).tap { note_dates(event, latest) }
      end
      Person.where(id: person_id).update_all(folded.merge(updated_at: Time.current)) if folded.any?
    end
  end

  FACT_EVENTS = { job_title: OrgGraph::Events::TitleChanged, manager_id: OrgGraph::Events::ManagerChanged }.freeze
  private_constant :FACT_EVENTS

  # @param latest [Hash, nil] the latest date the stream held for each column
  #   before this event, when the caller folds the stream itself; read from
  #   the stream when nil.
  def columns(event, latest = nil)
    data = event.data
    case event
    when OrgGraph::Events::PersonRecorded
      { status: STATUS.fetch(data[:employment_status]),
        **current(event, latest, job_title: data[:title], manager_id: data[:manager_id]) }
    when OrgGraph::Events::TitleChanged then current(event, latest, job_title: data[:title])
    when OrgGraph::Events::ManagerChanged then current(event, latest, manager_id: data[:manager_id])
    when OrgGraph::Events::PersonLeft then { status: "inactive" }
    when OrgGraph::Events::PersonJoined, OrgGraph::Events::PersonReturned then { status: "active" }
    end
  end

  # Events on the same date resolve by the order learned, so only a strictly
  # later date holds its ground.
  def current(event, latest, **columns)
    columns.reject do |column, _|
      held = latest ? latest[column] : latest_before(event, FACT_EVENTS.fetch(column))
      held.to_s > event.data[:effective_on].to_s
    end
  end

  def latest_before(event, event_class)
    stream = EventStreamNaming.person_stream(event.data[:person_id], tenant: ActsAsTenant.current_tenant)
    Projections::Replayer.event_store.read.stream(stream).of_type([ OrgGraph::Events::PersonRecorded, event_class ])
         .to(event.event_id).each.map { it.data[:effective_on].to_s }.max
  end

  def note_dates(event, latest)
    dated = event.is_a?(OrgGraph::Events::PersonRecorded) ? FACT_EVENTS.keys : FACT_EVENTS.select { |_, klass| event.is_a?(klass) }.keys
    dated.each { latest[it] = [ latest[it].to_s, event.data[:effective_on].to_s ].max }
  end
end
