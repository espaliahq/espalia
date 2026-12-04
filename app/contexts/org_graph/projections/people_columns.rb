# frozen_string_literal: true

# Synchronous projection of the operational columns of `people` from the
# person streams: `job_title`, `manager_id` and `status`.
#
# Writes only those columns, and only for a tenant cut over to the Org Graph
# ({Tenant#org_graph_people_projected?}). Until then the HRIS sync writes
# them and this projection writes nothing. The identifier columns, and the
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

  # The people whose stream holds their `PersonRecorded`, in one query.
  #
  # @param tenant [Tenant]
  # @return [Array<String>] person ids
  def self.recorded_person_ids(tenant)
    prefix = EventStreamNaming.person_stream("", tenant:)
    sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL, "#{prefix}%", OrgGraph::Events::PersonRecorded.name ])
      SELECT DISTINCT streams.stream FROM event_store_events_in_streams streams
      JOIN event_store_events events ON events.event_id = streams.event_id
      WHERE streams.stream LIKE ? AND events.event_type = ?
    SQL
    ActiveRecord::Base.connection.select_values(sql).map { it.delete_prefix(prefix) }
  end

  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::TitleChanged, OrgGraph::Events::ManagerChanged,
      OrgGraph::Events::PersonJoined, OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]
  end

  # Writes each recorded person of a cut-over tenant the columns their stream
  # ends on. A replay then has nothing to write, so no one passes through an
  # earlier state: a leaver never reads as active. Leaves anyone without a
  # stream, a tenant the sync still writes, and `forgotten_at`, alone.
  #
  # @param tenant [Tenant]
  def self.reset!(tenant:)
    return unless tenant.reload.org_graph_people_projected?

    ActsAsTenant.with_tenant(tenant) do
      projection = new
      recorded_person_ids(tenant).sort.each { projection.rewrite(it) }
    end
  end

  # Folds the person's stream through the handlers' own {#columns} and writes
  # the result in one statement, holding the lock a write to the stream
  # takes, so no event lands between the read and the write.
  #
  # @param person_id [String]
  def rewrite(person_id)
    ActiveRecord::Base.transaction do
      OrgGraph::Repository.new.lock_person(person_id)
      folded = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person_id))
                    .of_type(self.class.handled_events).each.reduce({}) { |held, event| held.merge(columns(event)) }
      Person.where(id: person_id).update_all(folded.merge(updated_at: Time.current)) if folded.any?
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

  FACT_EVENTS = { job_title: OrgGraph::Events::TitleChanged, manager_id: OrgGraph::Events::ManagerChanged }.freeze
  private_constant :FACT_EVENTS

  def columns(event)
    data = event.data
    case event
    when OrgGraph::Events::PersonRecorded
      { status: STATUS.fetch(data[:employment_status]),
        **current(event, job_title: data[:title], manager_id: data[:manager_id]) }
    when OrgGraph::Events::TitleChanged then current(event, job_title: data[:title])
    when OrgGraph::Events::ManagerChanged then current(event, manager_id: data[:manager_id])
    when OrgGraph::Events::PersonLeft then { status: "inactive" }
    when OrgGraph::Events::PersonJoined, OrgGraph::Events::PersonReturned then { status: "active" }
    end
  end

  def current(event, **columns)
    columns.reject { |column, _| dated_later?(event, FACT_EVENTS.fetch(column)) }
  end

  # Events on the same date resolve by the order learned, so only a strictly
  # later date holds its ground.
  def dated_later?(event, event_class)
    stream = EventStreamNaming.person_stream(event.data[:person_id], tenant: ActsAsTenant.current_tenant)
    Rails.configuration.event_store.read.stream(stream).of_type([ OrgGraph::Events::PersonRecorded, event_class ])
         .to(event.event_id).each.any? { it.data[:effective_on].to_s > event.data[:effective_on].to_s }
  end
end
