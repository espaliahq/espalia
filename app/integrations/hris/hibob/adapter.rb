# frozen_string_literal: true

# HiBob HRIS adapter. Syncs employee data from HiBob into Person records.
#
# Instantiated per-tenant with that tenant's credentials. Each sync upserts
# employees, resolves managers, records Org Graph differences, deactivates removed + offboards
# inactive (withdraw from open cycles, unassign), auto-link users, and assign
# to framework roles/levels.
#
# @example
#   adapter = Hris::Hibob::Adapter.new(tenant)
#   result = adapter.sync_people
#   # => { created: 5, updated: 12, deactivated: 1, assigned: 4, ... }
#
class Hris::Hibob::Adapter < Hris::BaseAdapter
  # The withdrawal/unassignment reason recorded on offboarding events
  # (Pass 3b). Never "cycle_closed" — that vocabulary is reserved for cycle
  # conclusion.
  OFFBOARD_REASON = "left_company"

  # HiBob field types whose values come from a named list, each with an id.
  LIST_TYPES = %w[list multi-list hierarchy-list].freeze

  # The columns {OrgGraph::Projections::PeopleColumns} writes once a tenant is cut over.
  PROJECTED_ATTRS = %i[job_title status].freeze

  # @return [String]
  def provider_name
    "hibob"
  end

  # Performs a full sync of employee data.
  #
  # The passes, in order:
  # 1. Fetch all employees, upsert Person records (without manager_id)
  # 2. Resolve manager_id via external_id → Person lookup
  # 2b. Record new people in the Org Graph, then write an event per fact that differs
  # 3. Deactivate HRIS-sourced people no longer in the API response, then
  #    offboard every inactive person still participating (Pass 3b —
  #    withdraw from open cycles, remove framework assignments)
  # 4. Auto-link TenantUsers to Person records by email
  # 5. Assign (or reassign) active people to framework roles/levels via
  #    role_mappings (inactive people are skipped — Pass 3b owns them)
  #
  # Once the tenant is cut over to the Org Graph, passes 1 to 3 leave
  # `job_title`, `manager_id` and `status` alone: Pass 2b's events write them
  # through {OrgGraph::Projections::PeopleColumns}, and Pass 3 records a leaving.
  # Once it is also fed from the Org Graph,
  # {OrgGraph::SyncHandlers::PersonDevelopmentFeed} follows each Org Graph
  # write and :person_development counts what it did. Pass 3b then offboards
  # only Espalia-held people, and Pass 5 only tallies the titles that resolve
  # to nothing.
  #
  # A tenant's first sync ({Tenant#hris_first_sync?}) cuts it over to both
  # first, in a short transaction of its own.
  #
  # @return [Hash] summary with :created, :updated, :deactivated, :offboarded, :org_graph_events,
  #   :person_development,
  #   :skipped_inactive, :assigned,
  #   :role_changed, :level_changed, :unchanged, :errors,
  #   :unmapped_titles, :missing_roles, :missing_levels, :missing_ordinals,
  #   :skipped_no_title, :forgotten_skipped, :levels_skipped_while_rebuilding,
  #   :people_skipped_while_rebuilding,
  #   :split_units (mirrored units whose people sit under different parents),
  #   :units_in_structures (mirrored units whose parent lies inside a unit's own structure)
  # @raise [Hris::SyncRefused] when a first sync's cut-over refuses, or the Org Graph does not feed Person Development
  # @raise [Hris::SyncDeferred] when a first sync meets a rebuild, or another job holding off the cut-over
  def sync_people
    @sync_correlation_id = correlation_id.presence || SecureRandom.uuid_v7
    unless_structure_rebuilding do |writable|
      @org_graph_writable = writable
      @held_back_leaver_ids = []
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

  # Fetches all employees from HiBob, handling pagination.
  #
  # @return [Array<Hash>] raw employee hashes
  def fetch_employees
    client.search_people(show_inactive: true)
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
    fields = client.get_fields
    unexpected!("fields response is not a list") unless fields.is_a?(Array) && fields.all?(Hash)

    lists = fields.any? { list_type?(it) } ? named_lists_by_id(client.get_named_lists) : {}
    fields.filter_map { |field| catalogue_field(field, lists) }
  end

  private

  # The passes of {#sync_people}; Passes 2b to 2d and the Org Graph half of
  # Pass 3 run only while {#org_graph_writable?}.
  def sync_people_with_org_graph
    first_sync = tenant.hris_first_sync?
    # A first sync that wrote no Org Graph facts would leave HRIS people behind, and never be first again.
    raise Hris::SyncDeferred, "The Org Graph structure is rebuilding; the first sync runs once it ends" if first_sync && !org_graph_writable?

    employees = fetch_employees
    result = build_initial_result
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
    ActiveRecord::Base.transaction do
      tenant.lock!
      next unless tenant.hris_first_sync?
      # A sweep or an erasure holding off cut-overs would make the cut-over refuse as if a sync were running.
      raise Hris::SyncDeferred, "Another job is holding off this tenant's cut-over; the first sync runs once it ends" unless cut_over_lock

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
    fed = tenant.person_development_fed?
    result[:person_development] = OrgGraph::SyncHandlers::PersonDevelopmentFeed.tally do
      ActsAsTenant.with_tenant(tenant) do
        external_id_map = {}
        managers = Hash.new { |found, ext_id| found[ext_id] = external_id_map[ext_id] || Person.find_by(external_id: ext_id) }
        manager_links = {}
        touched_person_ids = []
        org_graph_facts = {}
        mirror_readings = {}
        projected = tenant.org_graph_people_projected?
        ensure_forgotten_recognisable!

        # Pass 1: Upsert all employees
        first_pass(employees, result, projected:) do |mapper, attrs, person|
          manager_ext_id = mapper.manager_external_id
          external_id_map[attrs[:external_id]] = person
          manager_links[person] = manager_ext_id if manager_ext_id.present?
          touched_person_ids << person.id
          org_graph_facts[person] = { title: attrs[:job_title], level: mapper.level_label, manager_external_id: manager_ext_id,
                                      manager_supplied: mapper.manager_supplied?,
                                      status: attrs[:status] }.compact.merge(mapper.org_graph_facts)
          mirror_readings[person] = mapper unless attrs[:status] == "inactive"
        end

        # Pass 2: Resolve manager relationships, unless the Org Graph writes them (Pass 2b)
        manager_links.each do |person, manager_ext_id|
          manager = managers[manager_ext_id]
          person.update!(manager: manager) if manager && person.manager_id != manager.id
        end unless projected

        # Pass 2b: Record new people in the Org Graph, then write each fact that differs.
        # A fed tenant's Person Development follows from these writes.
        record_org_graph_differences(org_graph_facts, managers, result)

        # Pass 2d: Mirror the structure levels HiBob provides, from each person's field
        mirror_structure_levels(mirror_readings, result)

        absent = absent_people(employees.filter_map { it["id"] }, result)
        leaving = Person.where(id: absent.where(status: "active").pluck(:id))

        # Pass 2c: Leave, in the Org Graph, everyone the response no longer holds
        record_org_graph_absences(absent, result)

        # Pass 3: Deactivate people no longer in HRIS
        deactivate_removed(leaving, result)

        # Pass 3b: Offboard every inactive person still participating —
        # withdraw from open cycles, remove framework assignments
        offboard_inactive(result, espalia_held_only: fed)

        # Pass 4: Auto-link TenantUsers to Person records by email
        auto_link_tenant_users

        # Pass 5: Assign (or reassign) to framework roles/levels
        assign_to_framework(result, touched_person_ids, dispatch: !fed)

        stamp_last_synced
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
  # @param projected [Boolean] whether the tenant is cut over to the Org Graph
  # @param write [Boolean]
  # @yieldparam mapper [Hris::Hibob::ResponseMapper]
  # @yieldparam attrs [Hash] the Person attributes the row was given
  # @yieldparam person [Person] the row, unsaved for a newcomer in a dry run
  def first_pass(employees, result, projected:, write: true)
    rows = Person.where(external_id: employees.filter_map { it["id"].presence&.to_s }).index_by(&:external_id)
    emails = employees.filter_map { it["email"].downcase.strip if it["email"].is_a?(String) }
    claims = Hris::Hibob::EmailClaims.new.preload([ *emails, *rows.values.map(&:email) ])
    adoptable = Person.where(forgotten_at: nil, external_id: nil, email: emails).index_by(&:id)
    employees.each do |raw_employee|
      mapper = Hris::Hibob::ResponseMapper.new(raw_employee, level_field_id: config.level_field_id, mapped_fields:)
      # Dev-only PII guard — pass-through outside development.
      attrs = Hris::DevNameWhimsifier.call(mapper.call)
      person = upsert_person(attrs, result, claims:, rows:, adoptable:, write:, projected:, started_on: mapper.org_graph_facts[:started_on])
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
    employees = client.search_people(fields: fields.uniq, show_inactive: true).select { it["id"].present? }
    ActsAsTenant.with_tenant(tenant) do
      kept = []
      first_pass(employees, build_initial_result, projected: tenant.org_graph_people_projected?, write: false) do |mapper, attrs, person|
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
    return Hris::Field.new(id:, name:, kind: :text) unless list_type?(field)

    type_data = field["typeData"]
    list_id = type_data["listId"].to_s if type_data.is_a?(Hash)
    Hris::Field.new(id:, name:, kind: :list, values: lists.fetch(list_id, []))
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
  # the sync ran. Stamp a freshly locked copy instead.
  def stamp_last_synced
    tenant.with_lock do
      tenant.hris_config.last_synced_at = Time.current
      tenant.hris_config.first_sync_stopped = nil
      tenant.hris_config.first_sync_stopped_at = nil
      tenant.save!
    end
  end

  # @return [Hris::Hibob::Client]
  def client
    @client ||= begin
      creds = tenant.hris_secrets
      Hris::Hibob::Client.new(
        service_user_id: creds.service_user_id,
        api_token: creds.api_token,
        level_field_id: config.level_field_id,
        mapped_fields:,
        structure_fields: mirrored_levels.map(&:provider_field)
      )
    end
  end

  # The levels whose units this sync mirrors, top first.
  #
  # @return [Array<OrgTaxonomyLevel>]
  def mirrored_levels
    return [] unless org_graph_writable?

    @mirrored_levels ||= ActsAsTenant.with_tenant(tenant) { Hris::LevelMirror.levels(provider_name) }
  end

  # Every Org Graph write checks who provides a fact, and the mirror reads
  # its levels, from tables `org_graph/structure` rebuilds. So a sync holds
  # that projection's guard from before it reads them until it finishes, and
  # a sync that starts during a rebuild writes nothing to the Org Graph: the
  # people it skips are counted apart from the errors, and the next sync
  # writes them. `writable` tells the block which.
  #
  # @yieldparam writable [Boolean]
  def unless_structure_rebuilding
    entered = false
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Structure::PROJECTION_NAME) do
      entered = true
      return yield(true)
    end
  rescue ProjectionVersion::Rebuilding
    raise if entered

    yield(false)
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
      offboarded: 0,
      org_graph_events: 0,
      skipped_inactive: 0,
      assigned: 0,
      role_changed: 0,
      level_changed: 0,
      unchanged: 0,
      skipped_no_title: 0,
      forgotten_skipped: 0,
      levels_skipped_while_rebuilding: 0,
      people_skipped_while_rebuilding: 0,
      errors: [],
      split_units: [],
      units_in_structures: [],
      unmapped_titles: Set.new,
      missing_roles: Set.new,
      missing_levels: Set.new,
      missing_ordinals: Set.new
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
  # For a tenant cut over to the Org Graph, a new person's row starts with
  # HiBob's title and status, so a leaver is never briefly active; from then
  # on their stream writes both.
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
  # @param projected [Boolean] whether the tenant is cut over to the Org Graph
  # @param started_on [String, nil] HiBob's start date, ISO 8601
  # @return [Person, nil] the created or updated person, nil when skipped or invalid
  def upsert_person(attrs, result, claims:, rows:, adoptable: {}, write: true, projected: false, started_on: nil)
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

    person.assign_attributes(attrs.except(:hris_raw_data, *(PROJECTED_ATTRS if projected && !is_new)))
    # A dry run reads only the fields it previews, so the payload it holds is not the one the sync would store.
    person.hris_raw_data = without_forgotten_manager(attrs[:hris_raw_data]) if write
    person.hris_source = "hibob"

    if person.changed? || is_new
      person.errors.add(:email, :taken) if claims.taken?(person)
      saved = person.errors.empty? && (write ? save_person(person, forgotten) : person.valid?)
      if saved
        is_new ? result[:created] += 1 : result[:updated] += 1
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
    Person.transaction do
      forgotten&.update_columns(forgotten_external_id_digest: nil)
      person.save || raise(ActiveRecord::Rollback)
    end
  end

  # Pass 2b: records a person the Org Graph has not seen, with the facts as
  # they stand (an inactive person as having left), and otherwise compares
  # each row's operational facts with their stream and writes an event for
  # each that differs. A fact the row
  # does not supply is left out, never cleared. A manager is read from the
  # row itself, so a lost manager is recorded even though Pass 2 never
  # clears one; a manager the sync cannot find, the person themself, or a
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
      today = Date.current

      rows.each do |person, row|
        facts = row.slice(:title, :level, :cost_centre, :site, :country, :fte, :employment_type)
        facts.merge!(manager_fact(row, person, managers))

        result[:org_graph_events] += handler.sync_person(person.id, provider: provider_name, effective_on: today,
          employment_status: org_graph_status(row[:status], row[:started_on], today),
          started_on: row[:started_on], left_on: row[:terminated_on], **facts)
      rescue => e
        result[:errors] << { person_id: person.id, error: e.message }
      end
    end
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

  # A cut-over tenant's status moves only through these events, so a leaver
  # the rebuild held back still reads as active: Pass 3b offboards them, and
  # Pass 5 must not assign them again.
  def hold_back_org_graph_differences(rows, result)
    @held_back_leaver_ids = rows.filter_map { |person, row| person.id if row[:status] == "inactive" }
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

    catalogue = begin
      fetch_field_catalogue
    rescue Hris::Hibob::Errors::Error => e
      Hris::LevelMirror.forget_parent_readings(mirrored_levels)
      result[:errors] << { error: "HiBob's field lists could not be read, so no structure level was mirrored: #{e.message}" }
      return
    end

    with_hris_event_context do
      Hris::LevelMirror.new(provider: provider_name, catalogue:, readings:, result:, levels: mirrored_levels).call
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
      today = Date.current

      absent.find_each do |person|
        result[:org_graph_events] += handler.record_absence(person.id, provider: provider_name, effective_on: today)
      rescue => e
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
    org_graph_status(attrs[:status], started_on, Date.current) == "employed"
  end

  # HiBob marks a hire active before they start, so a start date still ahead
  # means pending. The status is HiBob's, never the row's: once the tenant is
  # cut over, the row holds only what the stream has already projected.
  #
  # @param status [String, nil] HiBob's status, "active" or "inactive"
  # @return [String] "left", "pending" or "employed"
  def org_graph_status(status, started_on, today)
    return "left" if status == "inactive"

    started_on.present? && Date.iso8601(started_on) > today ? "pending" : "employed"
  end

  # Marks HRIS-sourced people as inactive if they no longer appear in the response.
  #
  # @param leaving [ActiveRecord::Relation<Person>] the absent people who were active before Pass 2c
  # @param result [Hash] running tally
  def deactivate_removed(leaving, result)
    return deactivate_in_org_graph(leaving, result) if tenant.org_graph_people_projected?

    leaving.find_each do |person|
      person.update!(status: "inactive")
      result[:deactivated] += 1
    end
  end

  # Pass 3 for a tenant cut over to the Org Graph: Pass 2c has already left
  # everyone recorded, so this counts them and records anyone the Org Graph
  # never saw as having left, with the facts on their row.
  #
  # @param stale_people [ActiveRecord::Relation<Person>]
  # @param result [Hash] running tally
  def deactivate_in_org_graph(stale_people, result)
    return unless org_graph_writable? # Pass 2c counted them

    with_hris_event_context do
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      recorded = OrgGraph::Projections::PeopleColumns.recorded_person_ids(tenant).to_set
      stale_people.find_each do |person|
        result[:org_graph_events] += record_as_left(handler, person) unless recorded.include?(person.id)
        result[:deactivated] += 1 if person.reload.status == "inactive"
      rescue => e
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
    today = Date.current
    providers = OrgGraph::Repository.new.fact_providers
    ours, espalias = first_record_facts(person).partition do |key, _|
      providers[OrgGraph::PersonAggregate::FACT_KINDS.fetch(key)] == provider_name
    end.map(&:to_h)
    Person.transaction(requires_new: true) do
      handler.sync_person(person.id, provider: provider_name, effective_on: today, employment_status: "left",
                                     **OrgGraph::PeopleCutover.leaving(person, on: today), **ours)
      espalias.compact.each do |key, value|
        handler.public_send(ESPALIA_CHANGES.fetch(key), person.id, value, provider: OrgGraph::StructureAggregate::ESPALIA, effective_on: today)
      end
    end
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).count
  end

  def first_record_facts(person)
    { title: person.job_title, manager_id: (person.manager_id unless person.manager_id == person.id) }
  end

  # Pass 3b: enforces the invariant "an inactive person holds no live
  # participation" — withdraws them from any OPEN cycle (a person-scoped
  # removal, never a conclusion) and removes their framework assignments so
  # they stop appearing in eligible-people lists and manager views.
  #
  # Deliberately state-driven rather than transition-driven: it sweeps every
  # inactive person with lingering participation, however they became
  # inactive (absent from the response — Pass 3; present with
  # `isActive: false` — Pass 1; or a manual admin edit), so each sync also
  # self-heals stragglers left by earlier code and the sweep is idempotent.
  #
  # Withdrawal must precede unassignment — the PersonDevelopment aggregate
  # refuses to unassign while the person is enrolled in a cycle.
  #
  # A returnee (seasonal / boomerang) reversing this is the normal new-hire
  # path: Pass 1 flips them back to active, Pass 5 re-assigns (their
  # assignment row is gone, so the `existing.nil?` branch fires), and
  # AutoEnrollNewAssignments enrolls them into any open cycle with a fresh
  # progress slate (plus prior-aligned-cycle rating seeds, if any).
  #
  # @param result [Hash] running tally
  def offboard_inactive(result, espalia_held_only: false)
    inactive_ids = (espalia_held_only ? Person.inactive.where(hris_source: nil) : inactive_or_held_back).select(:id)

    open_enrollments = AssessmentCycleEnrollment.active
      .where(person_id: inactive_ids)
      .joins(:cycle).where(assessment_cycles: { status: "open" })
      .to_a.group_by(&:person_id)
    assignments = PersonFrameworkAssignment
      .where(person_id: inactive_ids)
      .to_a.group_by(&:person_id)
    return if open_enrollments.empty? && assignments.empty?

    with_hris_event_context do
      cycles_handler = AssessmentCycles::CommandHandler.new
      pd_handler = PersonDevelopment::CommandHandler.new

      (open_enrollments.keys | assignments.keys).each do |person_id|
        Array(open_enrollments[person_id]).each do |enrollment|
          cycles_handler.unenroll(enrollment.cycle_id, person_id, OFFBOARD_REASON)
        end
        Array(assignments[person_id]).each do |assignment|
          pd_handler.offboard_from_framework(person_id, assignment.framework_id)
        end
        result[:offboarded] += 1
      rescue => e
        result[:errors] << { person_id: person_id, error: e.message }
      end
    end
  end

  # Wraps event-dispatching sync passes (3b + 5) in the shared provenance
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
        Rails.logger.warn("[hris] account #{tu.id} left unlinked: #{e.message}")
      end
    end
  end

  # Assigns (or reassigns) touched Person records to framework roles/levels.
  #
  # Uses config.role_mappings to match job_title → framework role.
  # Level ordinal comes from the mapping (Mode 1) or falls back to
  # person.hris_level_ordinal (Mode 2). The resolution itself is
  # {Integrations::HrisTitleResolution} — shared with the integrations page
  # and the MCP tools, so they can't describe a different sync.
  #
  # Dispatches one of three commands per person:
  # - `assign_to_framework` — no existing assignment
  # - `change_person_role` — role differs (level also changes, role-scoped)
  # - `change_person_level` — only level differs
  #
  # The entire loop runs inside `event_store.with_metadata(tenant_id:)` so
  # the CurrentAssessment projection can resolve tenant context, AND inside
  # `AuditMetadata.with(:hris, ...)` so every event is attributable to a sync
  # run (vs a web request or MCP client) and correlated by a single run id in
  # the activity log. `actor_id` is intentionally nil — an HRIS sync has no
  # human actor; the `correlation_id` (the enqueuing job's id, or a fresh
  # uuid when run inline) is the unit of attribution.
  #
  # @param result [Hash] running tally of sync results
  # @param touched_person_ids [Array<String>] Person ids touched in Pass 1
  def assign_to_framework(result, touched_person_ids, dispatch: true)
    return if config.role_mappings.blank?
    return if touched_person_ids.empty?

    resolution = Integrations::HrisTitleResolution.new(tenant)
    framework = resolution.framework
    return if framework.nil?

    with_hris_event_context do
      command_handler = PersonDevelopment::CommandHandler.new

      resolution.rows(Person.where(id: touched_person_ids)).each do |row|
        # HiBob returns inactive employees too (show_inactive: true) —
        # they are offboarded by Pass 3b, never (re-)assigned here.
        if row.status == Integrations::HrisPersonRow::STATUS_INACTIVE || held_back_leaver?(row.person)
          result[:skipped_inactive] += 1
          next
        end

        unresolved = tally_unresolved(row, result)
        next unless dispatch

        dispatch_framework_assignment(row: row, framework: framework, command_handler: command_handler, result: result) unless unresolved
        record_reporting_manager(person: row.person, framework: framework, command_handler: command_handler)
      end
    end
  end

  # A fed tenant's held-back leaver waits for the next sync's PersonLeft, as
  # the feed follows the Org Graph, which still has them employed.
  def inactive_or_held_back = Person.inactive.or(Person.where(id: Array(@held_back_leaver_ids)))

  def held_back_leaver?(person) = Array(@held_back_leaver_ids).include?(person.id)

  # Dispatches the command a resolved row calls for, or tallies why it can't.
  #
  # @param row [Integrations::HrisPersonRow]
  # @param framework [FrameworkState::Framework]
  # @param command_handler [PersonDevelopment::CommandHandler]
  # @param result [Hash]
  def dispatch_framework_assignment(row:, framework:, command_handler:, result:)
    person = row.person

    case row.status
    when Integrations::HrisPersonRow::STATUS_PENDING_SYNC
      command_handler.assign_to_framework(person.id, framework.framework_id, row.role.role_id, row.level.level_id)
      result[:assigned] += 1
    when Integrations::HrisPersonRow::STATUS_ASSIGNED
      result[:unchanged] += 1
    when Integrations::HrisPersonRow::STATUS_DRIFT
      if row.assignment.role_id != row.role.role_id
        command_handler.change_person_role(person.id, framework.framework_id, row.role.role_id, row.level.level_id)
        result[:role_changed] += 1
      else
        command_handler.change_person_level(person.id, framework.framework_id, row.level.level_id)
        result[:level_changed] += 1
      end
    end
  end

  # Tallies why a row's title resolves to nothing. A fed tenant's sync runs
  # only this, so its result still names the titles that need a mapping.
  #
  # @param row [Integrations::HrisPersonRow]
  # @param result [Hash]
  # @return [Boolean] whether the row resolves to nothing
  def tally_unresolved(row, result)
    person = row.person
    case row.status
    when Integrations::HrisPersonRow::STATUS_NO_TITLE
      result[:skipped_no_title] += 1
    when Integrations::HrisPersonRow::STATUS_UNMAPPED
      result[:unmapped_titles] << person.job_title
    when Integrations::HrisPersonRow::STATUS_MISSING_ROLE
      result[:missing_roles] << row.mapping.framework_role_code
    when Integrations::HrisPersonRow::STATUS_MISSING_ORDINAL
      result[:missing_ordinals] << { title: person.job_title, code: row.mapping.framework_role_code }
    when Integrations::HrisPersonRow::STATUS_MISSING_LEVEL
      result[:missing_levels] << { code: row.mapping.framework_role_code, ordinal: row.resolved_ordinal }
    else
      return false
    end
    true
  end

  # Records the reporting manager as a first-class fact on the stream so the
  # aggregate / policy can gate manager-rating authority. Runs for every touched
  # person that has a framework assignment — independent of whether Pass 5's
  # mapping succeeded — so a re-managed person whose title later becomes unmapped
  # still gets a fresh recording. Idempotent: a no-op when unchanged, when the
  # person has no manager, or when they have no assignment yet.
  #
  # @param person [Person]
  # @param framework [FrameworkState::Framework]
  # @param command_handler [PersonDevelopment::CommandHandler]
  def record_reporting_manager(person:, framework:, command_handler:)
    return unless PersonFrameworkAssignment.exists?(
      person_id: person.id, framework_id: framework.framework_id
    )

    command_handler.record_reporting_manager(
      person.id, framework.framework_id, person.manager_id, source: "hris"
    )
  end
end
