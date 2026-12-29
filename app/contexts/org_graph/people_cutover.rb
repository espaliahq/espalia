# frozen_string_literal: true

# Moves one tenant's `job_title`, `manager_id` and `status` from the HRIS
# sync to {OrgGraph::Projections::PeopleColumns}, for good.
#
# The cut-over records every person who has no stream yet, from their row,
# then rebuilds the columns from the streams and compares them with the rows
# as they stood. It commits only when nothing differs, or when the operator
# accepts the streams' values. Everything runs in one transaction, so a dry
# run is the same work rolled back.
#
# @example
#   cutover = OrgGraph::PeopleCutover.new(tenant)
#   cutover.run(apply: false) # => #<data Report ...>
#   cutover.run(apply: true)
class OrgGraph::PeopleCutover
  # What a run found and did. Ids only, never names or emails.
  #
  # @!attribute recorded [Array<String>] people recorded from their row
  # @!attribute failed [Hash{String => String}] person id to the class of the error that stopped it
  # @!attribute differences [Hash{String => Array<String>}] column to the ids whose rebuilt value differs
  # @!attribute applied [Boolean] whether the tenant is now cut over
  # @!attribute left_on_sources [Hash{String => Integer}] how many leavers recorded
  #   from their row took their leaving date from each source
  Report = Data.define(:recorded, :failed, :differences, :applied, :left_on_sources)

  # The tenant's people are already cut over.
  class AlreadyCutOver < ArgumentError
    include ErrorReportLog::Refusal

    REFUSAL = "Tenant is already cut over"

    def initialize(msg = REFUSAL) = super
  end

  # A sync holds the tenant's cut-over lock.
  class SyncRunning < RuntimeError
    include ErrorReportLog::Refusal

    REFUSAL = "A sync is running for this tenant; try again once it ends"

    def initialize(msg = REFUSAL) = super
  end

  # The kinds of fact {row_facts} records.
  RECORDED_FACTS = %w[employment_status title manager].freeze

  # Holds off a cut-over of the tenant while the block runs, so a sync that
  # read the flag at its start finishes before the flag can change. Any
  # number of holders can overlap. The tenant is reloaded once the lock is
  # held, so the block reads the flag as the last cut-over left it.
  #
  # @param tenant [Tenant]
  # @yield the work that must not straddle a cut-over
  def self.hold_off(tenant)
    ProjectionVersion.holding do |held, adapter|
      held << lock_key(tenant) if ProjectionVersion.take_session_locks(lock_key(tenant), adapter:).first
      tenant.reload
      yield
    end
  end

  # Whether {hold_off} would start at once: false while a cut-over of
  # the tenant holds the lock. Holds nothing once it answers.
  # Uncached, as a job's query cache would replay the first answer.
  #
  # @param tenant [Tenant]
  # @return [Boolean]
  def self.clear_to_hold?(tenant)
    held = ProjectionVersion.take_session_locks(lock_key(tenant), wait: false).first
    ProjectionVersion.release_session_locks([ lock_key(tenant) ]) if held
    held
  end

  # @param tenant [Tenant]
  # @return [Integer]
  def self.lock_key(tenant)
    Zlib.crc32("org-graph-people-cutover:#{tenant.id}")
  end

  # The facts to record someone with from their row. A person carrying an
  # HRIS external id is recorded as that provider's; anyone else, such as
  # someone added by hand or on first sign-in, as Espalia's. A leaver leaves
  # on the date {leaving} finds; a later termination date is kept only for
  # someone recorded as their HRIS's, as Espalia holds no HRIS date.
  #
  # @param person [Person]
  # @param on [Date] the cut-over date, the tenant's today unless given
  # @return [Hash] keywords for {OrgGraph::CommandHandler#record_person}
  def self.row_facts(person, on: Tenant.today)
    employment_status = OrgGraph::Projections::PeopleColumns.employment_status(person.status)
    provider = provider_for(person)
    leaving = leaving(person, on:) if employment_status == "left"
    leaving = leaving.except(:upcoming_left_on) if leaving && provider == OrgGraph::StructureAggregate::ESPALIA
    { provider:, effective_on: on, employment_status:,
      title: person.job_title, manager_id: person.manager_id == person.id ? nil : person.manager_id, **leaving }
  end

  # When a leaver left, from the best evidence their row holds, shared by
  # the cut-over and a sync so the two agree. Nothing records when a row
  # became inactive, so an inactive row's last update stands in for it, but
  # only from before that day. Any later write moves it, so it can fall
  # after they truly left. A termination date after `on` doesn't date the
  # leaving; it is held as upcoming, to correct the date on its day.
  #
  # @param person [Person]
  # @param on [Date] the day they are first recorded: the cut-over date, or a sign-in or sync after it
  # @return [Hash] :left_on and :left_on_source, one of {OrgGraph::PersonAggregate::LEFT_ON_SOURCES},
  #   and :upcoming_left_on when the termination date falls after `on`
  def self.leaving(person, on: Tenant.today)
    terminated_on = Hris::BaseAdapter.terminated_on(person)&.then { Date.iso8601(it) }
    evidence = { "hris_termination_date" => terminated_on,
                 "row_updated" => (Tenant.current!.today(at: person.updated_at) if person.updated_at && person.status == "inactive")&.then { it if it < on } }
    source, left_on = evidence.find { |_, date| date && date <= on } || [ "first_recorded", on ]
    { left_on:, left_on_source: source, **({ upcoming_left_on: terminated_on } if terminated_on && terminated_on > on) }
  end

  # The provider {OrgGraph::CommandHandler} lets record the person: their
  # HRIS, while it carries their external id and holds each fact recorded,
  # and otherwise Espalia. Facts split between the two can't be recorded in
  # one command, and the refusal names the fact.
  #
  # @param person [Person]
  # @return [String]
  def self.provider_for(person)
    source = person.hris_source if person.external_id.present?
    providers = OrgGraph::Repository.new.fact_providers
    held = RECORDED_FACTS.all? { providers.fetch(it, OrgGraph::StructureAggregate::ESPALIA) == source }
    held ? source : OrgGraph::StructureAggregate::ESPALIA
  end

  # @param tenant [Tenant]
  # @param correlation_id [String, nil] the run the events belong to, such as a first sync's
  def initialize(tenant, correlation_id: nil)
    @tenant = tenant
    @correlation_id = correlation_id
  end

  # @param apply [Boolean] commit the cut-over when it is clean; false rolls everything back
  # @param accept_stream [Boolean] commit even when a column differs, taking the stream's value
  # @return [Report]
  def run(apply:, accept_stream: false)
    raise AlreadyCutOver if @tenant.reload.org_graph_people_projected?

    report = nil
    ActiveRecord::Base.transaction do
      raise SyncRunning unless exclusive_lock

      # Held until the cut-over commits, so no write to anyone's stream
      # lands while the columns are folded from them.
      lock_structure
      @tenant.lock!("FOR NO KEY UPDATE")
      raise AlreadyCutOver if @tenant.org_graph_people_projected?

      ActsAsTenant.with_tenant(@tenant) do
        before = snapshot
        recorded, failed, left_on_sources = record_unrecorded(on: @tenant.today)
        @tenant.update!(org_graph_people_projected_at: Time.current)
        rebuild
        differences = compare(before, snapshot)

        applied = apply && failed.empty? && (differences.empty? || accept_stream)
        report = Report.new(recorded:, failed:, differences:, applied:, left_on_sources:)
      end
      raise ActiveRecord::Rollback unless report.applied
    end
    @tenant.reload
    report
  end

  # Records one person from their row as the cut-over does, then rolls it back, so a console can show the error
  # the report names only by class. The synchronous subscribers to a recorded person write only this database,
  # take only transaction-scoped locks, and enqueue a job only once the write commits, so the rollback leaves nothing.
  #
  # @param person_id [String] an id the report listed under could not be recorded
  # @return [Exception, nil] the error that stopped them, or nil when they record cleanly
  # @raise [AlreadyCutOver] if the tenant is already cut over
  # @raise [SyncRunning] while a sync runs for the tenant
  def failure_for(person_id)
    raise AlreadyCutOver if @tenant.reload.org_graph_people_projected?

    failure = nil
    ActiveRecord::Base.transaction do
      raise SyncRunning unless exclusive_lock

      lock_structure
      ActsAsTenant.with_tenant(@tenant) do
        AuditMetadata.with(acting_via: :system, correlation_id: SecureRandom.uuid_v7) do
          AuditMetadata.wrap_event_store { failure = record_failure(person_id) }
        end
      end
      raise ActiveRecord::Rollback
    end
    failure
  end

  private

  def record_failure(person_id)
    person = Person.find(person_id)
    facts = self.class.row_facts(person, on: @tenant.today)
    ActiveRecord::Base.transaction(requires_new: true) { recorder.record_person(person.id, **facts) }
    nil
  rescue => e
    e
  end

  def recorder = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  def lock_structure = ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.lock_structure }

  def exclusive_lock
    sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_try_advisory_xact_lock(?)", self.class.lock_key(@tenant) ])
    ActiveRecord::Base.connection.select_value(sql)
  end

  def snapshot
    Person.pluck(:id, *OrgGraph::Projections::PeopleColumns::COLUMNS).to_h { |id, *values| [ id, values ] }
  end

  def compare(before, after)
    differences = Hash.new { |all, column| all[column] = [] }
    before.each do |id, values|
      OrgGraph::Projections::PeopleColumns::COLUMNS.each_with_index do |column, index|
        differences[column] << id unless values[index] == after.fetch(id)[index]
      end
    end
    differences.to_h { |column, ids| [ column, ids.sort ] }
  end

  def rebuild = OrgGraph::Projections::PeopleColumns.fold!(tenant: @tenant, lock: :structure_held)

  def record_unrecorded(on:)
    handler = recorder
    recorded = []
    failed = {}
    left_on_sources = Hash.new(0)

    AuditMetadata.with(acting_via: :system, correlation_id: @correlation_id || SecureRandom.uuid_v7) do
      AuditMetadata.wrap_event_store do
        Person.where.not(id: recorded_ids).find_each do |person|
          facts = ActiveRecord::Base.transaction(requires_new: true) do
            self.class.row_facts(person, on:).tap { handler.record_person(person.id, **it) }
          end
          recorded << person.id
          left_on_sources[facts[:left_on_source]] += 1 if facts[:left_on_source]
        rescue => e
          failed[person.id] = e.class.name
        end
      end
    end
    [ recorded.sort, failed, left_on_sources.sort_by { |source, _| OrgGraph::PersonAggregate::LEFT_ON_SOURCES.index(source) }.to_h ]
  end

  def recorded_ids
    OrgGraph::Projections::PeopleColumns.recorded_person_ids(@tenant)
  end
end
