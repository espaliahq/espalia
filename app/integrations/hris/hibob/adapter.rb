# frozen_string_literal: true

# HiBob HRIS adapter. Syncs employee data from HiBob into Person records.
#
# Instantiated per-tenant with that tenant's credentials. Each sync upserts
# employees, records Org Graph differences, records the
# people HiBob no longer returns as having left, and links users by email.
# Person Development follows the Org Graph, so the sync assigns and offboards
# no one itself.
#
# @example
#   adapter = Hris::Hibob::Adapter.new(tenant)
#   result = adapter.sync_people
#   # => { created: 5, updated: 12, deactivated: 1, org_graph_events: 17, person_development: { assign: 2 }, ... }
#
class Hris::Hibob::Adapter < Hris::BaseAdapter
  # HiBob field types whose values come from a named list, each with an id.
  LIST_TYPES = %w[list multi-list hierarchy-list].freeze

  # The columns {OrgGraph::Projections::PeopleColumns} writes, which the sync sets only on a new row.
  PROJECTED_ATTRS = %i[job_title status].freeze

  # @return [String]
  def provider_name
    "hibob"
  end

  # Performs a full sync of employee data.
  #
  # The passes, in order:
  # 1. Fetch all employees, upsert Person records (without manager_id)
  # 2b. Record new people in the Org Graph, then write an event per fact that differs
  # 3. Record HRIS-sourced people no longer in the API response as having left
  # 4. Auto-link TenantUsers to Person records by email
  #
  # It runs only for a tenant whose people the Org Graph holds and whose
  # Person Development it feeds, and raises {Hris::SyncRefused} for any
  # other. Pass 1 sets `job_title` and `status` only on a row it inserts.
  # Every later write of them, and every write of `manager_id`, comes from the
  # Org Graph: Pass 2b's events write them through
  # {OrgGraph::Projections::PeopleColumns}, and Pass 3 records a leaving.
  # {OrgGraph::SyncHandlers::PersonDevelopmentFeed} follows each Org Graph
  # write, and :person_development counts what it did.
  #
  # A tenant's first sync ({Tenant#hris_first_sync?}) cuts it over to both
  # first, in a short transaction of its own.
  #
  # @return [Hash] summary with :created, :updated, :deactivated, :org_graph_events,
  #   :person_development, :errors, :forgotten_skipped, :levels_skipped_while_rebuilding,
  #   :people_skipped_while_rebuilding,
  #   :leavings_held_while_rebuilding (the people the brake held back during a rebuild, whom no other key counts),
  #   :org_graph_skipped_after_account_change (the Org Graph writes skipped once another HRIS account was saved or the HRIS disconnected),
  #   :people_skipped_after_account_change (the rows Pass 1 left unsaved from then on),
  #   :newcomers_recorded_from_rows (the people this run saved whose record it skipped, queued to be recorded from their rows),
  #   :split_units (mirrored units whose people sit under different parents),
  #   :units_in_structures (mirrored units whose parent lies inside a unit's own structure)
  # @raise [Hris::SyncRefused] when a first sync's cut-over refuses, or the Org Graph does not hold the tenant's people or feed their Person Development
  # @raise [Hris::SyncDeferred] when a first sync meets a rebuild, or another job holding off the cut-over
  def sync_people
    @sync_correlation_id = correlation_id.presence || SecureRandom.uuid_v7
    unless_org_graph_rebuilding do |writable|
      @org_graph_writable = writable
      sync_people_with_org_graph
    end
  end

  # Asks HiBob for one field beside the id of each person the sync places,
  # and never pulls the rest of anyone's record. HiBob's own active filter
  # would drop people on leave and hires yet to start, so it reads everyone
  # and runs the sync's own first pass over them without writing.
  #
  # @param field_id [String]
  # @param kind [Symbol] :list or :text
  # @param alongside [String, nil] see {Hris::BaseAdapter#read_field}
  # @return [Hash{String => Hris::FieldValue}]
  def read_field(field_id, kind:, alongside: nil)
    placed_values(field_id, kind:, alongside:).to_h { |external_id, _, value| [ external_id, value ] }
  end

  # The row each value lands on, adopted by email or not, as Pass 1 decides it.
  #
  # @see Hris::BaseAdapter#read_field_rows
  def read_field_rows(field_id, kind:, alongside: nil)
    placed_values(field_id, kind:, alongside:).map { |_, person_id, value| [ person_id, value ] }
  end

  # Fetches every employee from HiBob, inactive ones included, in one response.
  #
  # @return [Array<Hash>] raw employee hashes
  def fetch_employees
    checked_client.search_people(show_inactive: true)
  end

  # HiBob marks a leaver `isActive: false`; a hire yet to start is active.
  # An empty response would protect nobody, so it raises instead.
  #
  # @return [Array<String>]
  # @raise [Hris::Hibob::Errors::UnexpectedResponseError] when HiBob returns no one
  def active_external_ids
    employees = fetch_employees
    unexpected!("returned no employees") if employees.blank?

    employees.reject { it["isActive"] == false }.filter_map { it["id"].presence&.to_s }
  end

  # A bare custom-column id, the form stored before the picker, as its path.
  #
  # @param field_id [String, nil]
  # @return [String, nil]
  def catalogue_id(field_id)
    Hris::Hibob::Client.field_path(field_id)
  end

  # Reads HiBob's field metadata and named lists into the catalogue.
  #
  # @return [Array<Hris::Field>]
  # @raise [Hris::Hibob::Errors::Error] when either call fails or answers
  #   with a body of the wrong shape
  def fetch_field_catalogue
    fields = catalogue_client.get_fields
    unexpected!("fields response is not a list") unless fields.is_a?(Array) && fields.all?(Hash)

    lists = fields.any? { list_type?(it) } ? named_lists_by_id(catalogue_client.get_named_lists) : {}
    fields.filter_map { |field| catalogue_field(field, lists) }
  end

  private

  # The passes of {#sync_people}; Passes 2b to 2d and the Org Graph half of
  # Pass 3 run only while {#org_graph_writable?}.
  def sync_people_with_org_graph
    first_sync = tenant.hris_first_sync?
    # A sync that will be refused asks HiBob for nothing.
    Hris::SyncRefused.check!(tenant) unless first_sync
    # A first sync that wrote no Org Graph facts would leave HRIS people behind, and never be first again.
    raise Hris::SyncDeferred, "The Org Graph structure is rebuilding; the first sync runs once it ends" if first_sync && !org_graph_writable?

    employees = fetch_employees
    result = build_initial_result
    record_refused_fields(result)
    cut_over_for_first_sync if first_sync

    # The flags are read once, so a cut-over waits for this sync to finish.
    OrgGraph::PeopleCutover.hold_off(tenant) { sync_passes(employees, result) }

    result
  end

  # A tenant's first sync cuts it over to the Org Graph before Pass 1, in one
  # short transaction of database work, and the passes then run as any
  # cut-over tenant's sync. Its hand-added people are recorded as Espalia's,
  # and Pass 1 adopts those HiBob holds by email. A cut-over that refuses
  # rolls back in a transaction this one swallows, so the refusal raises to
  # undo both.
  #
  # @raise [Hris::SyncRefused] when either cut-over refuses
  # @raise [Hris::SyncDeferred] when another job holds off the cut-over, or a projection it writes is rebuilding
  def cut_over_for_first_sync
    # Cut over while HiBob answered: sync as any cut-over tenant, without waiting on another job's hold.
    return unless tenant.reload.hris_first_sync?

    ActiveRecord::Base.transaction do
      # A sweep or an erasure holding off cut-overs would make the cut-over refuse as if a sync were running.
      raise Hris::SyncDeferred, "Another job is holding off this tenant's cut-over; the first sync runs once it ends" unless cut_over_lock

      ActsAsTenant.with_tenant(tenant) { OrgGraph::Repository.new.lock_structure }
      tenant.lock!("FOR NO KEY UPDATE")
      next unless tenant.hris_first_sync?

      people = OrgGraph::PeopleCutover.new(tenant, correlation_id: @sync_correlation_id).run(apply: true)
      raise Hris::SyncRefused.first_sync(people_cutover_refusal(people)) unless people.applied

      development = OrgGraph::PersonDevelopmentCutover.new(tenant, correlation_id: @sync_correlation_id).run(apply: true)
      raise Hris::SyncRefused.first_sync(development.refusal) unless development.applied
    end
  rescue StandardError => e
    # A rollback leaves the cut-over's stamps unsaved on this tenant, and the job locks it to note the stop.
    tenant.reload
    raise Hris::SyncDeferred, e.message if e.is_a?(ProjectionVersion::Rebuilding)

    raise
  end

  def cut_over_lock
    sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_try_advisory_xact_lock(?)", OrgGraph::PeopleCutover.lock_key(tenant) ])
    ActiveRecord::Base.connection.select_value(sql)
  end

  def people_cutover_refusal(report)
    return "#{people_count(report.failed.size)} could not be recorded" if report.failed.any?

    "the Org Graph would change #{report.differences.keys.join(', ')} for #{people_count(report.differences.values.flatten.uniq.size)}"
  end

  def people_count(count) = "#{count} #{count == 1 ? 'person' : 'people'}"

  def sync_passes(employees, result)
    Hris::SyncRefused.check!(tenant)
    result[:person_development] = OrgGraph::SyncHandlers::PersonDevelopmentFeed.tally do
      ActsAsTenant.with_tenant(tenant) do
        external_id_map = {}
        managers = Hash.new { |found, ext_id| found[ext_id] = external_id_map[ext_id] || Person.find_by(external_id: ext_id) }
        org_graph_facts = {}
        mirror_readings = {}
        ensure_forgotten_recognisable!

        # Pass 1: Upsert all employees
        first_pass(employees, result) do |mapper, attrs, person|
          manager_ext_id = mapper.manager_external_id
          external_id_map[attrs[:external_id]] = person
          org_graph_facts[person] = { title: attrs[:job_title], level: mapper.level_label, manager_external_id: manager_ext_id,
                                      manager_supplied: mapper.manager_supplied?,
                                      status: attrs[:status] }.compact.merge(mapper.org_graph_facts)
          mirror_readings[person] = mapper unless attrs[:status] == "inactive"
        end

        current_ids = employees.filter_map { it["id"] }
        turning = org_graph_facts.keys.select { turning_inactive?(it, org_graph_facts[it]) }
        hold = hold_leavings?(current_ids, turning, result)

        # Pass 2b: Record new people in the Org Graph, then write each fact that differs.
        # A fed tenant's Person Development follows from these writes.
        record_org_graph_differences(hold ? org_graph_facts.except(*turning) : org_graph_facts, managers, result)

        # Pass 2d: Mirror the structure levels HiBob provides, from each person's field
        mirror_structure_levels(mirror_readings, result)

        absent = absent_people(current_ids, result)
        leaving = Person.where(id: absent.where(status: "active").pluck(:id))

        # Pass 2c: Leave, in the Org Graph, everyone the response no longer holds
        record_org_graph_absences(absent, result)

        # Pass 3: Record people no longer in HRIS as having left
        deactivate_in_org_graph(leaving, result)

        # Pass 4: Auto-link TenantUsers to Person records by email
        auto_link_tenant_users

        note_writes_skipped(result)
        stamp_last_synced
        apply_confirmed_leavings(result)
      ensure
        record_unrecorded_newcomers
      end
    end
  end

  # What {#read_field} asks for to tell whom the sync keeps: Pass 1 refuses a newcomer with no name.
  READ_FIELD_IDENTITY = %w[root.id root.isActive root.email root.firstName root.surname root.displayName work.startDate].freeze

  # Pass 1: each employee's row, matched by HRIS id, adopted by email or
  # created, in response order. A dry run (`write: false`) saves nothing but
  # decides the same way, so the field preview counts whom the sync places.
  #
  # @param employees [Array<Hash>] HiBob's response
  # @param result [Hash] running tally
  # @param write [Boolean]
  # @yieldparam mapper [Hris::Hibob::ResponseMapper]
  # @yieldparam attrs [Hash] the Person attributes the row was given
  # @yieldparam person [Person] the row, unsaved for a newcomer in a dry run
  def first_pass(employees, result, write: true)
    rows = Person.where(external_id: employees.filter_map { it["id"].presence&.to_s }).index_by(&:external_id)
    emails = employees.filter_map { it["email"].downcase.strip if it["email"].is_a?(String) }
    claims = Hris::Hibob::EmailClaims.new.preload([ *emails, *rows.values.map(&:email) ])
    adoptable = Person.where(forgotten_at: nil, external_id: nil, email: emails).index_by(&:id)
    employees.each do |raw_employee|
      mapper = Hris::Hibob::ResponseMapper.new(raw_employee, **asked_fields)
      # Dev-only PII guard — pass-through outside development.
      attrs = Hris::DevNameWhimsifier.call(mapper.call)
      person = upsert_person(attrs, result, claims:, rows:, adoptable:, write:, started_on: mapper.org_graph_facts[:started_on])
      yield mapper, attrs, person if person
    rescue OrgGraph::Forgetting::KeyMissing
      raise
    rescue => e
      result[:errors] << { external_id: raw_employee["id"], email: raw_employee["email"], error: e.message }
    end
  end

  # Each person Pass 1 keeps whom the Org Graph then places, with their row
  # and the field's value: a leaver still claims and frees emails in the walk,
  # so they leave only after it, and so does a leaver rehired but yet to start.
  #
  # @return [Array<(String, String, Hris::FieldValue)>] external id, row id
  #   (nil for a newcomer) and value
  def placed_values(field_id, kind:, alongside:)
    fields = [ *READ_FIELD_IDENTITY, catalogue_id(field_id) ]
    fields << Hris::Hibob::ResponseMapper::FACT_PATHS.fetch(alongside).join(".") if alongside
    employees = checked_client.search_people(fields: fields.uniq, show_inactive: true).select { it["id"].present? }
    ActsAsTenant.with_tenant(tenant) do
      kept = []
      first_pass(employees, build_initial_result, write: false) do |mapper, attrs, person|
        kept << [ mapper, attrs, person ] unless attrs[:status] == "inactive"
      end
      left = OrgLeaver.where(person_id: kept.filter_map { it.last.id }).pluck(:person_id).to_set
      kept.filter_map do |mapper, attrs, person|
        # The Org Graph takes a leaver back once HiBob has them employed, on the sync date if no start date is given.
        next if left.include?(person.id) && !employed?(attrs, mapper.started_on)

        [ attrs[:external_id].to_s, person.id, mapper.field_value(field_id, kind:, alongside:) ]
      end
    end
  end

  # @param field [Hash] one entry of GET /company/people/fields
  # @param lists [Hash{String => Array<Hris::Field::Value>}]
  # @return [Hris::Field, nil] nil for an entry with no path
  def catalogue_field(field, lists)
    id = field["jsonPath"].presence || field["id"].presence
    return if id.nil?

    name = field["name"].presence || id
    about = { category: field["categoryId"].presence&.to_s, field_type: field["type"].presence&.to_s }
    return Hris::Field.new(id:, name:, kind: :text, **about) unless list_type?(field)

    type_data = field["typeData"]
    list_id = type_data["listId"].to_s if type_data.is_a?(Hash)
    Hris::Field.new(id:, name:, kind: :list, values: lists.fetch(list_id, []), **about)
  end

  def list_type?(field) = LIST_TYPES.include?(field["type"])

  # HiBob documents the named lists as an array of `{ name, items }`. An
  # object keyed by list name is read too, as no live response has yet
  # confirmed which shape a tenant's account answers with. Either way a
  # field's `typeData.listId` is the list's key.
  #
  # @param response [Array<Hash>, Hash]
  # @return [Hash{String => Array<Hris::Field::Value>}]
  def named_lists_by_id(response)
    lists = case response
    when Array then response
    when Hash then response.map { |key, list| list.is_a?(Hash) ? list.merge("name" => key) : list }
    end
    unexpected!("named lists response is not a list") unless lists&.all?(Hash)

    lists.to_h { |list| [ list["name"].to_s, list_values(list_entries(list)) ] }
  end

  # HiBob documents a list's entries under `items`; its per-list example
  # shows `values`. A list with neither array is a body of the wrong shape,
  # such as an error, and must not read as a list with no values.
  #
  # @param list [Hash]
  # @return [Array<Hash>]
  def list_entries(list)
    entries = list.key?("items") ? list["items"] : list["values"]
    unexpected!("named list #{list["name"].inspect} has no items") unless entries.is_a?(Array)

    entries
  end

  # Flattens a hierarchy list, so a value at any depth can be chosen. An
  # archived value takes its children with it, and a value with no id is
  # left out, since nothing could refer to it.
  #
  # @param items [Array<Hash>, nil]
  # @return [Array<Hris::Field::Value>]
  def list_values(items)
    unexpected!("named list items are not a list") unless items.nil? || items.is_a?(Array)

    items.to_a.flat_map do |item|
      unexpected!("named list item is not an object") unless item.is_a?(Hash)
      next [] if item["archived"] || item["id"].blank?

      [ Hris::Field::Value.new(id: item["id"].to_s, name: item["name"].presence || item["value"].to_s),
        *list_values(item["children"]) ]
    end
  end

  # @param detail [String]
  # @raise [Hris::Hibob::Errors::UnexpectedResponseError]
  def unexpected!(detail)
    raise Hris::Hibob::Errors::UnexpectedResponseError, "HiBob #{detail}"
  end

  # `config` was read when the sync started; saving it would write back the
  # role mappings as they stood then, reverting any an admin changed while
  # the sync ran. Stamp a freshly locked copy instead, and only while the
  # account is the one the run began under: one saved or disconnected since
  # has not been synced.
  def stamp_last_synced
    tenant.with_lock do
      next unless tenant.hris_account_as?(@began_as)

      tenant.hris_config.last_synced_at = Time.current
      tenant.hris_config.first_sync_stopped = nil
      tenant.hris_config.first_sync_stopped_at = nil
      tenant.save!
    end
  end

  # Asks for the stored fields {#field_check} passes, and no other.
  #
  # @return [Hris::Hibob::Client]
  def client
    @client ||= Hris::Hibob::Client.new(service_user_id: tenant.hris_secrets.service_user_id, api_token: tenant.hris_secrets.api_token,
                                        **asked_fields, structure_fields: checked_levels.map(&:provider_field))
  end

  # The level and fact fields {#field_check} passes. The base request can
  # return a field the check refused, so the mapper reads only these, whoever
  # built the client.
  #
  # @return [Hash{Symbol => Object}]
  def asked_fields
    @asked_fields ||= { level_field_id: (config.level_field_id if field_check.passes?(config.level_field_id)),
                        mapped_fields: mapped_fields.select { |_, field_id| field_check.passes?(field_id) } }
  end

  # {#client}, once {#field_check} has run, so no one's record is read before
  # the check, whoever built the client.
  #
  # @return [Hris::Hibob::Client]
  def checked_client = asked_fields && client

  # The mappable facts with a part whose mapped field {#field_check} refused
  # or couldn't check, so the Org Graph records them but doesn't compare them.
  #
  # @return [Array<String>]
  def withheld_facts
    @withheld_facts ||= begin
      withheld_parts = mapped_fields.keys.map(&:to_s) - asked_fields[:mapped_fields].keys.map(&:to_s)
      OrgGraph::StructureAggregate::MAPPABLE_FIELDS.select { |_, parts| parts.intersect?(withheld_parts) }.keys
    end
  end

  # The field list needs no stored field, so it is read before {#client} is
  # built, which waits on its check.
  #
  # @return [Hris::Hibob::Client]
  def catalogue_client
    @client || (@catalogue_client ||= Hris::Hibob::Client.new(service_user_id: tenant.hris_secrets.service_user_id,
                                                              api_token: tenant.hris_secrets.api_token))
  end

  # The stored fields checked against a catalogue read once for this sync.
  #
  # @return [Hris::StoredFieldCheck]
  def field_check
    @field_check ||= begin
      stored = stored_fields
      check = ->(catalogue, error = nil) { Hris::StoredFieldCheck.new(stored, catalogue:, error:, catalogue_id: method(:catalogue_id)) }
      begin
        check.call(stored.any? ? fetch_field_catalogue : [])
      rescue Hris::Hibob::Errors::Error => e
        check.call(nil, e)
      end
    end
  end

  # @return [Array<Hris::StoredFieldCheck::Stored>]
  def stored_fields
    [ Hris::StoredFieldCheck::Stored.new(setting: "level_field", field_id: config.level_field_id),
      *mapped_fields.map { |part, field_id| Hris::StoredFieldCheck::Stored.new(setting: "fact:#{part}", field_id:) },
      *mirrored_levels.map { Hris::StoredFieldCheck::Stored.new(setting: "level:#{it.id}", field_id: it.provider_field) } ]
      .select { it.field_id.present? }
  end

  # Records the stored fields the request left out, once {#field_check} has
  # built it. A field list it couldn't read checked nothing, so the issues
  # stand and the result says why every stored field was left out.
  #
  # @param result [Hash]
  # @return [void]
  def record_refused_fields(result)
    return unless defined?(@field_check)

    if field_check.catalogue
      ActsAsTenant.with_tenant(tenant) do
        HrisSyncIssue.replace_refused_fields(provider: provider_name, refused: field_check.refused, today: tenant.today,
                                             keep_levels: !org_graph_writable?)
      end
    elsif stored_fields.any?
      result[:errors] << { error: "HiBob's field lists could not be read (#{field_check.error.class.name}), so no level or fact field was asked for." }
    end
  end

  # The mirrored levels whose field passes {#field_check}.
  #
  # @return [Array<OrgTaxonomyLevel>]
  def checked_levels = mirrored_levels.select { field_check.passes?(it.provider_field) }

  # The levels whose units this sync mirrors, top first.
  #
  # @return [Array<OrgTaxonomyLevel>]
  def mirrored_levels
    return [] unless org_graph_writable?

    @mirrored_levels ||= ActsAsTenant.with_tenant(tenant) { Hris::LevelMirror.levels(provider_name) }
  end

  # Every Org Graph write checks who provides a fact, and the mirror reads
  # its levels, from tables `org_graph/structure` rebuilds; and a write is
  # refused while any table its events feed rebuilds. So a sync holds the
  # guard of the structure and of every reader of the events it writes from
  # before it reads them until it finishes, and a sync that starts during
  # any of those rebuilds writes nothing to the Org Graph: the people it
  # skips are counted apart from the errors, and the next sync writes them.
  # `writable` tells the block which.
  #
  # @yieldparam writable [Boolean]
  def unless_org_graph_rebuilding
    entered = false
    ProjectionVersion.unless_rebuilding(*org_graph_readers) do
      entered = true
      return yield(true)
    end
  rescue ProjectionVersion::Rebuilding
    raise if entered

    yield(false)
  end

  # A sync never forgets anyone, so the readers of a forgetting aren't held.
  def org_graph_readers
    written = OrgGraph::Events.constants.map { OrgGraph::Events.const_get(it) }.grep(Class) - [ OrgGraph::Events::PersonForgotten ]
    ([ OrgGraph::Projections::Structure::PROJECTION_NAME ] +
      Projections::RebuildReaders.by_event.values_at(*written).compact.flatten).uniq.sort
  end

  # Outside a sync, as for a field preview, nothing is held back.
  def org_graph_writable?
    @org_graph_writable != false
  end

  # The fields the tenant's Org Graph mapping names for HiBob.
  #
  # @return [Hash{String => String}]
  def mapped_fields
    @mapped_fields ||= ActsAsTenant.with_tenant(tenant) { OrgFactProvider.fields_for(provider_name) }
  end

  # @return [Hash] result hash seeded with zero counters and empty sets
  def build_initial_result
    {
      created: 0,
      updated: 0,
      deactivated: 0,
      org_graph_events: 0,
      forgotten_skipped: 0,
      levels_skipped_while_rebuilding: 0,
      people_skipped_while_rebuilding: 0,
      leavings_held_while_rebuilding: 0,
      org_graph_skipped_after_account_change: 0, people_skipped_after_account_change: 0,
      newcomers_recorded_from_rows: 0,
      errors: [],
      split_units: [],
      units_in_structures: []
    }
  end

  # Upserts a single Person from mapped attributes.
  #
  # Matches by external_id first, then falls back to email. The email match
  # claims only a person with no external id: one created by hand before the
  # sync was set up. A person who already holds another external id is a
  # different identity (a rehire under a new id, say), so the row is
  # skipped and reported rather than merged into their history.
  #
  # A new person's row starts with HiBob's title and status, so a leaver is
  # never briefly active; from then on their stream writes both.
  #
  # An id that matches a forgotten person's digest is skipped and counted as
  # `forgotten_skipped` while they are gone or yet to start. Once they are
  # back at work they get a new record, never linked to the forgotten one,
  # and the old row gives up its digest in the same transaction.
  #
  # @param attrs [Hash] Person-compatible attributes
  # @param result [Hash] running tally of sync results
  # @param claims [Hris::Hibob::EmailClaims] who holds each email so far in this walk
  # @param rows [Hash{String => Person}] each row by HRIS id so far in this walk
  # @param adoptable [Hash{String => Person}] each row with no HRIS id that holds an email in the response, by id
  # @param write [Boolean] false to decide without saving, for a preview
  # @param started_on [String, nil] HiBob's start date, ISO 8601
  # @return [Person, nil] the created or updated person, nil when skipped or invalid
  def upsert_person(attrs, result, claims:, rows:, adoptable: {}, write: true, started_on: nil)
    external_id = attrs[:external_id].to_s
    person = external_id.present? ? rows[external_id] : Person.find_by(external_id: attrs[:external_id])
    forgotten = forgotten_person(attrs[:external_id]) unless person
    if forgotten && !back_at_work?(attrs, started_on)
      result[:forgotten_skipped] += 1
      return nil
    end
    unless person
      holder = claims.holder(attrs[:email])
      if holder&.external_id.present?
        result[:errors] << {
          external_id: attrs[:external_id],
          email: attrs[:email],
          error: "Email belongs to a person with another HRIS id (#{holder.external_id}); not merged"
        }
        return nil
      end
      person = adoptable.fetch(holder.person_id) { Person.where(forgotten_at: nil).find_by(id: holder.person_id) } if holder
    end
    person ||= Person.new
    is_new = person.new_record?
    held_email = person.email

    person.assign_attributes(attrs.except(:hris_raw_data, *(PROJECTED_ATTRS unless is_new)))
    # A dry run reads only the fields it previews, so the payload it holds is not the one the sync would store.
    person.hris_raw_data = without_forgotten_manager(attrs[:hris_raw_data]) if write
    person.hris_source = "hibob"

    if person.changed? || is_new
      person.errors.add(:email, :taken) if claims.taken?(person)
      saved = person.errors.empty? && (write ? save_person(person, forgotten) : person.valid?)
      if saved
        is_new ? result[:created] += 1 : result[:updated] += 1
        (@saved_this_run ||= Set.new) << person.id if write
      elsif write && @account_changed
        person.restore_attributes if person.persisted?
        return nil
      else
        result[:errors] << {
          external_id: attrs[:external_id],
          email: attrs[:email],
          error: person.errors.full_messages.join(", ")
        }
        # The walk hands this row on to a later employee with the same id or email.
        person.restore_attributes.then { person.errors.clear } if person.persisted?
        return nil
      end
    end

    claims.move(person, from: held_email)
    rows[external_id] = person if external_id.present?
    person
  end

  # A person back at work takes the forgotten row's digest in the same transaction.
  def save_person(person, forgotten)
    writing_as_began(skipped_as: :people) do
      forgotten&.update_columns(forgotten_external_id_digest: nil)
      person.save || raise(ActiveRecord::Rollback)
    end
  end

  # Pass 2b: records a person the Org Graph has not seen, with the facts as
  # they stand (an inactive person as having left), and otherwise compares
  # each row's operational facts with their stream and writes an event for
  # each that differs. A fact the row
  # does not supply is left out, never cleared. A manager is read from the
  # row itself, so a lost manager is recorded too; a manager the sync cannot find, the person themself, or a
  # manager field HiBob withheld is left uncompared. A change in employment status is written too, a join
  # on the start date and a leaving on the termination date when HiBob holds
  # them; a leaver's other facts are not compared.
  #
  # @param rows [Hash{Person => Hash}] title, level, manager_external_id, manager_supplied and
  #   HiBob's status and the mapper's {Hris::Hibob::ResponseMapper#org_graph_facts} per person
  # @param managers [Hash{String => Person, nil}] each manager external id, resolved once
  # @param result [Hash] running tally
  def record_org_graph_differences(rows, managers, result)
    return hold_back_org_graph_differences(rows, result) unless org_graph_writable?

    with_hris_event_context do
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      today = tenant.today

      rows.each do |person, row|
        facts = row.slice(:title, :level, :cost_centre, :site, :country, :fte, :employment_type)
        facts.merge!(manager_fact(row, person, managers))

        written = writing_as_began do
          write_confirmed_leaving(person.id) do
            handler.sync_person(person.id, provider: provider_name, effective_on: today,
              employment_status: org_graph_status(row[:status], row[:started_on], today),
              started_on: row[:started_on], left_on: row[:terminated_on], withheld: withheld_facts,
              syncing_as: -> { syncing_as_digest }, **facts) do |held_left_on, held_return|
              note_leaving_date_held(person, row, held_left_on)
              note_return_held(person, held_return)
            end
          end
        end
        note_unrecorded_newcomer(person, started_on: row[:started_on]) if written.nil? && @account_changed
        result[:org_graph_events] += written.to_i
      rescue => e
        # A person's error can quote their own dates or FTE, so it is reported without its message.
        report(e.exception(""), person_id: person.id)
        result[:errors] << { person_id: person.id, error: e.message }
      end
    end
  end

  # A row the Org Graph now agrees with clears the person's issue; one whose
  # leaving a return held raises it. An inactive row whose termination date
  # HiBob didn't return says nothing about the dates, so it keeps the issue.
  def note_leaving_date_held(person, row, held_left_on)
    unless held_left_on
      return if row[:status] == "inactive" && !row.key?(:terminated_on)

      return HrisSyncIssue.clear_leaving_date_held(person.id, syncing_as: @began_as)
    end

    HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: provider_name, hris_left_on: row[:terminated_on].to_date,
                                           held_left_on:, today: tenant.today, syncing_as: @began_as)
  end

  # A sync that holds the person's return raises their issue, with the
  # leaving it falls before; any other row clears it, whether HiBob now
  # dates the return after the leaving or reports them left again.
  def note_return_held(person, held_return)
    return HrisSyncIssue.clear_return_held(person.id, syncing_as: @began_as) unless held_return

    hris_returned_on, held_left_on = held_return
    HrisSyncIssue.record_return_held(person_id: person.id, provider: provider_name, hris_returned_on:, held_left_on:,
                                     today: tenant.today, syncing_as: @began_as)
  end

  # The manager fact a row supplies: an explicit null clears it, and a field
  # HiBob withheld, a manager the sync cannot find, or the person themself
  # supplies nothing.
  def manager_fact(row, person, managers)
    return {} unless row[:manager_supplied]
    return { manager_id: nil } if row[:manager_external_id].nil?

    manager = managers[row[:manager_external_id]]
    manager && manager != person ? { manager_id: manager.id } : {}
  end

  def hold_back_org_graph_differences(rows, result)
    result[:people_skipped_while_rebuilding] += rows.size
  end

  # A failed catalogue read mirrors nothing, so no unit retires for want of
  # its list. A rebuild of the units or members mirrors nothing either, and
  # the next sync mirrors as usual; it is counted apart from the errors, since
  # every deploy that rebuilds would otherwise raise one.
  #
  # @param readings [Hash{Person => Hris::Hibob::ResponseMapper}] current people
  # @param result [Hash] running tally
  def mirror_structure_levels(readings, result)
    return Hris::LevelMirror.forget_every_parent_reading unless org_graph_writable?
    return if mirrored_levels.empty?

    unless field_check.catalogue
      Hris::LevelMirror.forget_parent_readings(mirrored_levels)
      result[:errors] << { error: "HiBob's field lists could not be read (#{field_check.error.class.name}), so no structure level was mirrored." }
      return
    end
    Hris::LevelMirror.forget_parent_readings(mirrored_levels - checked_levels)
    return if checked_levels.empty?

    with_hris_event_context do
      Hris::LevelMirror.new(provider: provider_name, catalogue: field_check.catalogue, readings:, result:, levels: checked_levels,
                            writing: method(:writing_as_began)).call
    end
  rescue ProjectionVersion::Rebuilding
    Hris::LevelMirror.forget_every_parent_reading
    result[:levels_skipped_while_rebuilding] += mirrored_levels.size
  end

  # A person HiBob stops returning has left, dated by the sync that first
  # misses them.
  #
  # @param absent [ActiveRecord::Relation<Person>] from {#absent_people}
  # @param result [Hash] running tally
  def record_org_graph_absences(absent, result)
    return result[:people_skipped_while_rebuilding] += absent.count unless org_graph_writable?

    with_hris_event_context do
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      today = tenant.today

      absent.find_each do |person|
        result[:org_graph_events] += writing_as_began do
          write_confirmed_leaving(person.id) { handler.record_absence(person.id, provider: provider_name, effective_on: today) }
        end.to_i
      rescue => e
        # A person's error can quote their own dates or FTE, so it is reported without its message.
        report(e.exception(""), person_id: person.id)
        result[:errors] << { person_id: person.id, error: e.message }
      end
    end
  end

  # A sync must recognise everyone already forgotten, so it refuses to run
  # without the key once anyone has been.
  #
  # @raise [OrgGraph::Forgetting::KeyMissing]
  def ensure_forgotten_recognisable!
    return unless forgotten_digests_held?

    OrgGraph::Forgetting.key!
  end

  def forgotten_digests_held?
    return @forgotten_digests_held if defined?(@forgotten_digests_held)

    @forgotten_digests_held = Person.where.not(forgotten_external_id_digest: nil).exists?
  end

  # @param external_id [String, nil]
  # @return [Person, nil] the forgotten row this HiBob id once belonged to
  # A report's payload keeps naming a manager who has been forgotten.
  def without_forgotten_manager(raw)
    manager_id = raw && Hris::Hibob::ResponseMapper.new(raw).manager_external_id
    return raw unless forgotten_person(manager_id) && !Person.exists?(external_id: manager_id.to_s)

    raw.deep_dup.tap do |copy|
      copy["work"]&.delete("reportsTo")
      copy.dig("humanReadable", "work")&.delete("reportsTo")
    end
  end

  def forgotten_person(external_id)
    return if external_id.blank? || !forgotten_digests_held?

    Person.find_by(forgotten_external_id_digest: OrgGraph::Forgetting.digest(tenant, provider_name, external_id.to_s))
  end

  # A forgotten person comes back only as a new record, and only once they
  # are back at work: neither a leaver, a hire yet to start, nor one with no
  # start date is recorded.
  def back_at_work?(attrs, started_on)
    started_on.present? && employed?(attrs, started_on)
  end

  def employed?(attrs, started_on)
    org_graph_status(attrs[:status], started_on, tenant.today) == "employed"
  end

  # Only while HiBob holds employment status: otherwise OrgGraph::CommandHandler#ensure_provides!
  # refuses #sync_person (Passes 2b and 3) and #record_absence (Pass 2c).
  def writes_leavings?
    OrgGraph::CommandHandler.holder("employment_status", source: provider_name,
                                                         providers: OrgGraph::Repository.new.fact_providers) == provider_name
  end

  # Someone employed whom this response marks inactive, so Pass 2b would leave them.
  def turning_inactive?(person, row)
    row[:status] == "inactive" && person.status == "active" && person.hris_source == provider_name && person.external_id.present?
  end

  # HiBob marks a hire active before they start, so a start date still ahead
  # means pending. The status is HiBob's, never the row's: the row holds only
  # what the stream has already projected.
  #
  # @param status [String, nil] HiBob's status, "active" or "inactive"
  # @return [String] "left", "pending" or "employed"
  def org_graph_status(status, started_on, today)
    return "left" if status == "inactive"

    started_on.present? && Date.iso8601(started_on) > today ? "pending" : "employed"
  end

  # Pass 3: Pass 2c has already left everyone recorded, so this counts them
  # and records anyone the Org Graph never saw as having left, with the facts
  # on their row.
  #
  # @param stale_people [ActiveRecord::Relation<Person>] the absent people who were active before Pass 2c
  # @param result [Hash] running tally
  def deactivate_in_org_graph(stale_people, result)
    return unless org_graph_writable? # Pass 2c counted them

    with_hris_event_context do
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      recorded = OrgGraph::Projections::PeopleColumns.recorded_person_ids(tenant).to_set
      stale_people.find_each do |person|
        unless recorded.include?(person.id)
          result[:org_graph_events] += writing_as_began { write_confirmed_leaving(person.id) { record_as_left(handler, person) } }.to_i
        end
        result[:deactivated] += 1 if person.reload.status == "inactive"
      rescue => e
        # A person's error can quote their own dates or FTE, so it is reported without its message.
        report(e.exception(""), person_id: person.id)
        result[:errors] << { person_id: person.id, error: e.message }
      end
    end
  end

  ESPALIA_CHANGES = { title: :change_title, manager_id: :change_manager }.freeze

  # Records a person with no stream as having left, keeping the title and
  # manager on their row. Each fact is written by whoever holds it on the
  # structure stream, which the commands check, since one command can't
  # carry facts split between HiBob and Espalia. They commit together, or a
  # half-written leaver would never be revisited.
  def record_as_left(handler, person)
    today = tenant.today
    providers = OrgGraph::Repository.new.fact_providers
    ours, espalias = first_record_facts(person).partition do |key, _|
      providers[OrgGraph::PersonAggregate::FACT_KINDS.fetch(key)] == provider_name
    end.map(&:to_h)
    Person.transaction(requires_new: true) do
      handler.sync_person(person.id, provider: provider_name, effective_on: today, employment_status: "left",
                                     syncing_as: -> { syncing_as_digest }, **OrgGraph::PeopleCutover.leaving(person, on: today), **ours)
      espalias.compact.each do |key, value|
        handler.public_send(ESPALIA_CHANGES.fetch(key), person.id, value, provider: OrgGraph::StructureAggregate::ESPALIA, effective_on: today)
      end
    end
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).count
  end

  def first_record_facts(person)
    { title: person.job_title, manager_id: (person.manager_id unless person.manager_id == person.id) }
  end

  # Wraps the sync's event-dispatching passes in the shared provenance
  # context: acting_via :hris + the sync's correlation_id on every event's
  # metadata, plus the tenant id the projections and replayer rely on.
  def with_hris_event_context(&block)
    AuditMetadata.with(acting_via: :hris, correlation_id: @sync_correlation_id || correlation_id.presence || SecureRandom.uuid_v7) do
      AuditMetadata.wrap_event_store do
        Rails.configuration.event_store.with_metadata(tenant_id: tenant.id, &block)
      end
    end
  end

  # Links TenantUser records to Person records by matching email.
  #
  # Runs after upsert so newly created Person records are available for
  # matching. A person another account already holds keeps that link.
  def auto_link_tenant_users
    with_hris_event_context do
      TenantUser.where(person_id: nil).includes(:user).find_each do |tu|
        person = Person.find_by(email: tu.user.email)
        next unless person
        next Rails.logger.warn("[hris] account #{tu.id} left unlinked: another account holds its person") if TenantUser.exists?(person_id: person.id)

        tu.link_to!(person, match: :hris_email)
      rescue AccountGrants::Aggregate::LinkRefused => e
        Rails.logger.warn("[hris] account #{tu.id} left unlinked: #{ErrorReportLog.describe(e)}")
      end
    end
  end
end
