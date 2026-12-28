# frozen_string_literal: true

# Abstract interface for HRIS integration adapters.
#
# Each HRIS provider (HiBob, BambooHR, etc.) implements this interface.
# Adapters are plain Ruby classes instantiated with a tenant — no global singletons.
#
# @abstract Subclasses must implement {#sync_people}, {#fetch_employees},
#   {#fetch_field_catalogue}, and {#provider_name}.
#
# @example
#   adapter = Integrations::Hris::Hibob::Adapter.new(tenant)
#   result = adapter.sync_people
#   # => { created: 5, updated: 12, deactivated: 1, errors: [] }
#
class Hris::BaseAdapter
  include Hris::FieldRows
  include Hris::SelectableField

  FIELD_CATALOGUE_TTL = 1.hour

  # A deliberate brake: when more of the employed people vanish from one
  # response than both of these, the sync marks nobody as left. A partial
  # response, such as a service user who lost sight of a department, looks
  # exactly like a mass leaving, and a leaving stays in history. The next
  # sync decides afresh.
  ABSENCE_BRAKE = { share: 0.10, people: 5 }.freeze

  # @param count [Integer] how many the change would remove
  # @param of [Integer] how many there are
  # @return [Boolean] whether removing them trips {ABSENCE_BRAKE}
  def self.over_brake?(count, of) = count > ABSENCE_BRAKE[:people] && count > of * ABSENCE_BRAKE[:share]

  # The adapter for the tenant's configured provider.
  #
  # @param tenant [Tenant]
  # @param correlation_id [String, nil]
  # @return [Hris::BaseAdapter]
  # @raise [ArgumentError] when the tenant has no provider Espalia knows
  def self.for(tenant, correlation_id: nil)
    case tenant.hris_config.provider
    when "hibob" then Hris::Hibob::Adapter.new(tenant, correlation_id:)
    else raise ArgumentError, "Unknown HRIS provider: #{tenant.hris_config.provider.inspect}"
    end
  end

  # The termination date in the HRIS record a person's row last stored.
  #
  # @param person [Person]
  # @return [String, nil] ISO date
  def self.terminated_on(person)
    raw = person.hris_raw_data
    return unless raw.is_a?(Hash)

    case person.hris_source
    when "hibob" then Hris::Hibob::ResponseMapper.terminated_on(raw)
    end
  end

  # @param tenant [Tenant] the tenant whose HRIS data to sync
  # @param correlation_id [String, nil] id correlating every event this
  #   sync run produces — typically the enqueuing job's id. Falls back to
  #   a fresh uuid per run when nil (see the adapter's audit wrap).
  def initialize(tenant, correlation_id: nil)
    @tenant = tenant
    @config = tenant.hris_config
    # A copy, as the passes reload the tenant: the settings a hold is recorded for are the ones the run began with.
    @began_as = tenant.dup
    @correlation_id = correlation_id
  end

  # Performs a full sync of employee data into Person records.
  #
  # @return [Hash] summary with :created, :updated, :deactivated, :errors counts
  def sync_people
    raise NotImplementedError, "#{self.class}#sync_people must be implemented"
  end

  # Fetches all employees from the HRIS API.
  #
  # @return [Array<Hash>] raw employee data from the HRIS
  def fetch_employees
    raise NotImplementedError, "#{self.class}#fetch_employees must be implemented"
  end

  # The ids of everyone the HRIS shows as employed or starting, so nobody
  # it still holds is forgotten. An HRIS error raises.
  #
  # @return [Array<String>]
  def active_external_ids
    raise NotImplementedError, "#{self.class}#active_external_ids must be implemented"
  end

  # The fields an admin can choose from, cached per tenant. An HRIS error
  # raises, and nothing is cached, so a failure never reads as "no fields".
  #
  # @return [Array<Hris::Field>]
  def field_catalogue
    cached = Rails.cache.fetch(field_catalogue_cache_key, expires_in: FIELD_CATALOGUE_TTL) do
      fetch_field_catalogue.map(&:to_h)
    end
    cached.map { Hris::Field.from_h(it) }
  end

  # The catalogue id a stored field reference stands for, so a value saved in
  # an older form still matches its field.
  #
  # @param field_id [String, nil]
  # @return [String, nil]
  def catalogue_id(field_id)
    field_id.presence
  end

  # Fetches the field catalogue from the HRIS API, uncached.
  #
  # @return [Array<Hris::Field>]
  def fetch_field_catalogue
    raise NotImplementedError, "#{self.class}#fetch_field_catalogue must be implemented"
  end

  # What one field holds for each person the next sync places, read live and
  # stored nowhere. "Places" means the people the sync's first pass keeps, so
  # a preview of this field counts whom the mirror would.
  #
  # @param field_id [String] the field's catalogue id
  # @param kind [Symbol] :list or :text
  # @param alongside [String, nil] a fact the sync writes this one only with,
  #   as country travels with site; whoever withholds it reads as withheld
  # @return [Hash{String => Hris::FieldValue}] keyed by the person's external id
  def read_field(field_id, kind:, alongside: nil)
    raise NotImplementedError, "#{self.class}#read_field must be implemented"
  end

  # Returns the provider name (e.g., "hibob", "bamboohr").
  #
  # @return [String]
  def provider_name
    raise NotImplementedError, "#{self.class}#provider_name must be implemented"
  end

  private

  # Records an error the sync rescued, with ids alone as its context.
  def report(error, **ids)
    Rails.error.report(error, handled: true, severity: :warning, context: { tenant_id: tenant.id, **ids })
  end

  # Whether this run's leavings trip {ABSENCE_BRAKE}. The first call for a
  # result decides the run, so {#absent_people} keeps a provider's verdict.
  #
  # @param current_external_ids [Array<String>] the ids the response holds
  # @param turning_inactive [Array<Person>] the employed people it marks inactive
  # @param result [Hash] running tally of sync results
  # @return [Boolean] true when nobody should be marked as left this run
  def hold_leavings?(current_external_ids, turning_inactive, result)
    return @leavings_held.last if @leavings_held&.first.equal?(result)

    held = brake_trips?(current_external_ids, turning_inactive, result)
    @leavings_held = [ result, held ]
    held
  end

  # The provider's people a response no longer holds. None when the response
  # is empty, or when {#hold_leavings?} holds this run, so a provider that
  # calls only this is still braked. A confirmed run gives only the people
  # the admin confirmed as missing, and the next sync weighs anyone else.
  #
  # @param current_external_ids [Array<String>] the ids the response holds
  # @param result [Hash] running tally of sync results
  # @param turning_inactive [Array<Person>] the employed people it marks inactive
  # @return [ActiveRecord::Relation<Person>]
  def absent_people(current_external_ids, result, turning_inactive: [])
    if current_external_ids.empty?
      record_empty_response
      result[:errors] << { error: "#{provider_label} returned nobody, so no one was marked as left" }
      return Person.none
    end
    return Person.none if hold_leavings?(current_external_ids, turning_inactive, result)

    absent = Person.where(hris_source: provider_name).where.not(external_id: nil).where.not(external_id: current_external_ids)
    @confirmed_leavings ? absent.where(id: @confirmed_leavings.last[:missing]) : absent
  end

  # An empty response never applies a confirmation, so it voids any pending
  # one in the transaction that records the hold. If the record fails, the
  # void still commits and the hold it answered is cleared; the sync then
  # fails with the record's error.
  def record_empty_response
    employed = Person.where(hris_source: provider_name, status: "active").where.not(external_id: nil).count
    return while_syncing_as_began { HrisSyncIssue.clear_leavings_held } if employed.zero? || !writes_leavings?

    counts = { would_leave: employed, missing: employed, inactive: 0, employed: }
    failed = nil
    void_pending_confirmation(counts) do |held|
      HrisSyncIssue.transaction(requires_new: true) do
        HrisSyncIssue.record_leavings_held(provider: provider_name, **counts, returned_nobody: true, syncing_as: @began_as)
      end
    rescue StandardError => failed
      begin
        HrisSyncIssue.clear_leavings_held(as_seen: held.map { [ it.id, it.updated_at ] })
      rescue StandardError
        raise failed
      end
    end
    raise failed if failed
  end

  # Voids a pending confirmation with what the run read, then runs the
  # block, given the hold it locked, in the same transaction. The hold is
  # taken after the tenant, as a confirming admin takes it.
  def void_pending_confirmation(counts, reason: "hold_changed")
    while_syncing_as_began do
      held = HrisSyncIssue.where(tenant:, kind: "leavings_held").lock.to_a
      HrisLeavingsConfirmation.void_pending!(counts: HrisLeavingsConfirmation.held_counts(counts), reason:)
      yield held if block_given?
    end
  end

  # Every write a run makes to the hold or a leavings confirmation goes
  # through here, so a run the stored settings no longer drive records,
  # takes, voids and clears none. The leaving-date rows answer to the account
  # alone ({HrisSyncIssue.record_leaving_date_held}). The tenant is taken
  # FOR KEY SHARE, before the hold and the confirmation, as saving the HRIS
  # settings takes it FOR UPDATE before it clears them.
  #
  # @return [Boolean] whether it ran the block: false when the run is stale
  def while_syncing_as_began
    HrisSyncIssue.transaction do
      next false unless syncing_as_began?

      yield
      true
    end
  end

  def syncing_as_began? = Tenant.where(id: tenant.id).lock("FOR KEY SHARE").first.hris_syncs_as?(@began_as)

  # Every write a run makes to the Org Graph goes through here, so a run that
  # began under another HRIS account, or before a disconnect, writes nothing
  # once that save commits. The next run, under the account saved, writes what
  # it reports. Switching the sync off mid-run doesn't stop it. The tenant is
  # taken FOR KEY SHARE in the transaction that writes, before the person and
  # structure streams, as saving or disconnecting the HRIS takes it FOR UPDATE.
  #
  # @param skipped_as [Symbol] :org_graph, or :people for a row Pass 1 saves
  # @return [Object, nil] what the block returned, or nil once the account changed
  def writing_as_began(skipped_as: :org_graph)
    return skip_write(skipped_as) if @account_changed

    Person.transaction(requires_new: true) do
      next skip_write(skipped_as, account_changed: true) unless Tenant.where(id: tenant.id).lock("FOR KEY SHARE").first.hris_account_as?(@began_as)

      yield
    end
  end

  def skip_write(kind, account_changed: false)
    @account_changed ||= account_changed
    (@writes_skipped ||= Hash.new(0))[kind] += 1
    nil
  end

  # Newcomers this run saved whose Org Graph record it then skipped are
  # recorded from their rows once the run ends, as nothing else would. The
  # row keeps no start date, so the one the run read goes with them.
  #
  # @param person [Person] the row whose Org Graph write was just skipped
  # @param started_on [String, nil] the start date the run read, ISO 8601
  def note_unrecorded_newcomer(person, started_on: nil)
    return unless @saved_this_run&.include?(person.id)

    @recorded_ids ||= OrgGraph::Projections::PeopleColumns.recorded_person_ids(tenant).to_set
    (@unrecorded_newcomers ||= {})[person.id] = started_on unless @recorded_ids.include?(person.id)
  end

  # @param result [Hash] running tally, which takes the count of writes skipped
  def note_writes_skipped(result)
    skipped = @writes_skipped || Hash.new(0)
    result[:org_graph_skipped_after_account_change] = skipped[:org_graph]
    result[:people_skipped_after_account_change] = skipped[:people]
    result[:newcomers_recorded_from_rows] = @unrecorded_newcomers.to_a.size
    return if skipped.values.sum.zero?

    Rails.logger.info("[Hris] Sync #{sync_correlation_id} for tenant #{tenant.id} skipped #{skipped[:org_graph]} Org Graph writes " \
                      "and #{skipped[:people]} people once the HRIS account changed, " \
                      "and records #{result[:newcomers_recorded_from_rows]} newcomers from their rows")
  end

  # Queued once every transaction the run is in has committed, so a rollback
  # takes none with it, and even when a later pass raises. A failure to queue
  # is reported and leaves the sync be.
  def record_unrecorded_newcomers
    newcomers = @unrecorded_newcomers.to_h
    return if newcomers.empty?

    ActiveRecord.after_all_transactions_commit do
      newcomers.each do |person_id, started_on|
        OrgGraph::RecordSignedInPersonJob.perform_later(tenant, person_id, started_on:)
      rescue => e
        Rails.error.report(e, context: { tenant_id: tenant.id, person_id:, job: "OrgGraph::RecordSignedInPersonJob" })
      end
    end
  end

  # @return [String, false] the account this run reads, for an upcoming
  #   leaving date to carry, or false once the settings it began with changed
  def syncing_as_digest = syncing_as_began? && tenant.hris_connection_digest(account_of: @began_as)

  def brake_trips?(current_external_ids, turning_inactive, result)
    @confirmed_leavings = @confirmation_withdrawn = @leavings_written = @leavings_to_write = nil
    return false if current_external_ids.empty?

    employed = Person.where(hris_source: provider_name, status: "active").where.not(external_id: nil)
    vanished_ids = employed.where.not(external_id: current_external_ids).pluck(:id)
    vanished = vanished_ids.size
    inactive = turning_inactive.size
    of = employed.count
    unless writes_leavings?
      while_syncing_as_began { HrisSyncIssue.clear_leavings_held } if org_graph_writable?
      return false
    end
    counts = { would_leave: vanished + inactive, missing: vanished, inactive:, employed: of }
    unless self.class.over_brake?(vanished + inactive, of)
      let_leavings_through(counts, result, vanished_ids + turning_inactive.map(&:id)) if org_graph_writable?
      return false
    end

    people_digest = HrisLeavingsConfirmation.people_digest(tenant, provider_name, vanished_ids + turning_inactive.map(&:id))
    return false if let_confirmed_leavings_through?(counts, people_digest, missing: vanished_ids, inactive: turning_inactive.map(&:id))

    while_syncing_as_began { HrisSyncIssue.record_leavings_held(provider: provider_name, **counts, people_digest:, syncing_as: @began_as) }
    result[:leavings_held_while_rebuilding] = vanished + inactive unless org_graph_writable?
    message = "#{vanished + inactive} of #{of} employed people would leave at once (#{vanished} missing from " \
      "#{provider_label}, #{inactive} marked inactive), more than #{(ABSENCE_BRAKE[:share] * 100).round}% and " \
      "#{ABSENCE_BRAKE[:people]} people, so no one was marked as left. " \
      "If this is a real change, an admin can let these leavings through once from the HRIS page."
    Rails.logger.warn("[Hris] Absence brake for tenant #{tenant.id}: #{message}")
    result[:errors] << { error: message }
    true
  end

  # A run under the brake voids a pending confirmation now, as below_brake:
  # the ordinary rule decides its leavings, not the confirmation.
  # It clears the hold at its end once {#clear_hold_once_leavings_written}
  # finds every leaving written.
  def let_leavings_through(counts, result, person_ids)
    held = nil
    void_pending_confirmation(counts, reason: "below_brake") { held = HrisSyncIssue.leavings_held_seen } or return
    @leavings_to_write = [ result, person_ids.to_set, held ]
  end

  # Whether an admin confirmed this hold: the same people, leaving counts and
  # provider. The attempt is committed before any leaving is written, and the
  # confirmation stays pending until {#apply_confirmed_leavings} settles it,
  # so a run that fails partway can let through fewer leavings, never more.
  # A sync that can't write the Org Graph leaves a matching confirmation for
  # one that can, unless its own hold, recorded again, no longer reads as the
  # confirmed one, and still voids one this hold no longer matches.
  def let_confirmed_leavings_through?(counts, people_digest, missing:, inactive:)
    confirmation = nil
    while_syncing_as_began do
      taken = HrisLeavingsConfirmation.take_for(hold_id: HrisSyncIssue.leavings_held&.id, provider: provider_name, counts:,
                                                people_digest:, connection_digest: tenant.hris_connection_digest(account_of: @began_as),
                                                syncing_as: @began_as)
      next unless taken && org_graph_writable?

      confirmation = taken if taken.record_attempt!(correlation_id: sync_correlation_id)
    end
    return false unless confirmation

    Rails.logger.warn("[Hris] Absence brake for tenant #{tenant.id}: confirmation #{confirmation.id} lets #{counts[:would_leave]} leavings through")
    @confirmed_leavings = [ confirmation, counts.stringify_keys, { missing:, inactive: } ]
    true
  end

  # Writes one leaving the run let through, noting it for
  # {#clear_hold_once_leavings_written}. For a confirmed leaving, every void updates the
  # confirmation row, so the write holds that row FOR NO KEY UPDATE: a void that
  # commits first stops it, and one that comes later waits for it to commit.
  # It takes that lock, never FOR SHARE, because it updates the row too: it
  # records each leaving on the run's attempt as it commits, and a shared lock
  # raised to an update would deadlock against a void already waiting on it.
  # The voiders are HrisLeavingsConfirmation.take_for and .void_pending!,
  # HrisSyncIssue.record_leavings_held and .clear_leavings_held,
  # HrisLeavingsConfirmation.confirm!, Tenant#disconnect_hris! and
  # Tenant#update_hris! when it changes the account. A new one must update the
  # row too, or it won't stop a run that is writing.
  # The tenant row comes first, FOR KEY SHARE, because a disconnect, or a save
  # that changes the account, locks it FOR UPDATE before it voids; the person
  # and structure streams come after. The hold is never taken here, so a voider
  # that locks the hold and then this row can't wait on a writer waiting on it.
  # Once the confirmation no longer stands, the run writes no more confirmed
  # leavings. Anyone else is written as before.
  #
  # @param person_id [String]
  # @yieldreturn [Integer] the events the block wrote
  # @return [Integer] the events written, or 0 when the confirmation no longer stands
  def write_confirmed_leaving(person_id)
    return yield.tap { leaving_written(person_id) } unless confirmed_leaving?(person_id)
    return 0 if @confirmation_withdrawn

    left = false
    written = Person.transaction(requires_new: true) do
      confirmation, counts, people = @confirmed_leavings
      unless syncing_as_began? && HrisLeavingsConfirmation.pending.where(id: confirmation.id).lock("FOR NO KEY UPDATE").pick(:id)
        @confirmation_withdrawn = true
        next 0
      end

      events = yield
      if (left = left_in_this_run?(person_id))
        counted = written_leavings(counts, people, leavings_written | [ person_id ])
        confirmation.record_leaving_written!(correlation_id: sync_correlation_id, counts: counted)
      end
      events
    end
    # Only once the leaving commits, so one rolled back is never counted.
    leavings_written << person_id if left
    written
  end

  # Takes a person off the leavings a run under the brake still has to write,
  # once the Org Graph holds them as left. A pass that writes nothing for them,
  # as Pass 2c does for someone it never recorded, leaves them on. Their row on
  # the notice goes with the leaving itself ({OrgGraph::SyncHandlers::UnwrittenLeavingClear}).
  def leaving_written(person_id)
    return unless @leavings_to_write&.dig(1)&.include?(person_id)

    @leavings_to_write[1].delete(person_id) if left_in_org_graph?(person_id)
  end

  def left_in_org_graph?(person_id) = OrgGraph::Repository.new.load_person(person_id).left?

  # Whether the run let this person's leaving through, and so writes it under {#write_confirmed_leaving}.
  def confirmed_leaving?(person_id)
    @confirmed_leavings.present? && @confirmed_leavings.last.values.any? { it.include?(person_id) }
  end

  # The confirmation has stopped this run's confirmed leavings, so the rest of it writes none.
  def confirmed_leavings_withdrawn? = @confirmation_withdrawn.present?

  def leavings_written = (@leavings_written ||= Set.new)

  # Whether this run wrote the person's leaving: an event of this sync's
  # correlation that leaves them, or records them as having left.
  def left_in_this_run?(person_id)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person_id)).to_a.any? do |event|
      event.metadata[:correlation_id] == sync_correlation_id &&
        (event.is_a?(OrgGraph::Events::PersonLeft) ||
          (event.is_a?(OrgGraph::Events::PersonRecorded) && event.data[:employment_status] == "left"))
    end
  end

  # Settles the confirmation this run let through, once its last pass has
  # written: applied, and the hold cleared, when it wrote every leaving it
  # let through; attempted with the leavings it wrote when it wrote fewer.
  # Only the leavings this run's own events record count, never who is
  # inactive afterwards. A confirmation voided during the run, even after its
  # last leaving, is already settled, so the run records and reports what it
  # wrote.
  #
  # @param result [Hash] running tally of sync results
  # @return [void]
  def apply_confirmed_leavings(result)
    clear_hold_once_leavings_written(result)
    confirmation, counts, people = @confirmed_leavings
    return unless confirmation

    written = written_leavings(counts, people)
    return if !confirmed_leavings_withdrawn? && settle_confirmed_leavings(confirmation, counts, written)

    confirmation.record_written!(correlation_id: sync_correlation_id, counts: written)
    cause = Tenant.find(tenant.id).hris_account_as?(@began_as) ? "The confirmation was withdrawn" : "The HRIS account changed"
    message = "#{cause} during this sync, so #{written['would_leave']} of " \
      "#{counts['would_leave']} confirmed leavings were written."
    Rails.logger.warn("[Hris] Absence brake for tenant #{tenant.id}: #{message}")
    result[:errors] << { error: message }
  end

  # A run the brake let through clears the hold only once every leaving it
  # decided on was written. One that stops before this leaves the hold for the
  # next sync to weigh afresh. One whose writes were refused leaves it too, and
  # records who wasn't written. Either touches the hold only as it read it when
  # it decided, so one a later run recorded stays. A leaving can commit and the
  # person's sync still raise after it, so each is checked against their stream.
  def clear_hold_once_leavings_written(result)
    run, unwritten, held = @leavings_to_write
    return unless run.equal?(result)

    while_syncing_as_began do
      unwritten = unwritten.reject { left_in_org_graph?(it) }
      next HrisSyncIssue.clear_leavings_held(as_seen: held) if unwritten.empty?

      HrisSyncIssue.record_leavings_unwritten(provider: provider_name, person_ids: unwritten, as_seen: held)
    end
    drop_unwritten_left_since(unwritten)
  end

  # The Org Graph's leaving handler can't delete a row this run hasn't yet
  # committed, so a leaving in flight while the run records the rest would stay
  # named. Once the rows commit, the run looks again under each person's stream
  # lock, holding nothing else: a leaving holds that lock until it commits, so
  # the look waits for it, and one that starts later finds the row and deletes
  # it. Should one still slip by, the next sync records the list afresh.
  def drop_unwritten_left_since(person_ids)
    repository = OrgGraph::Repository.new
    person_ids.each do |person_id|
      ActiveRecord::Base.transaction do
        repository.lock_person(person_id)
        HrisSyncIssue.clear_leaving_unwritten(person_id) if left_in_org_graph?(person_id)
      end
    end
  end

  # A run that falls short names whom it couldn't mark as left beside the
  # hold it leaves standing, once that hold carries its mark.
  #
  # @return [Boolean] false when the confirmation was settled meanwhile, or the run is stale
  def settle_confirmed_leavings(confirmation, counts, written)
    settled = false
    recorded = []
    while_syncing_as_began do
      next settled = confirmation.apply!(correlation_id: sync_correlation_id, counts:) if written == counts

      settled = confirmation.fall_short!(correlation_id: sync_correlation_id, counts: written)
      recorded = record_confirmed_leavings_unwritten(confirmation) if settled
    end
    drop_unwritten_left_since(recorded)
    settled
  end

  # Only while the hold still reads as this shortfall left it: a sync that
  # records it again since speaks for it instead.
  #
  # @return [Array<String>] the people it recorded
  def record_confirmed_leavings_unwritten(confirmation)
    held = HrisSyncIssue.where(kind: "leavings_held").order(:id).to_a
    return [] unless held.one? && held.first.shortfall_of == confirmation.id

    unwritten = @confirmed_leavings.last.values.flatten.uniq.reject { leavings_written.include?(it) || left_in_org_graph?(it) }
    HrisSyncIssue.record_leavings_unwritten(provider: provider_name, person_ids: unwritten, as_seen: held.map { [ it.id, it.updated_at ] })
    unwritten
  end

  def written_leavings(counts, people, written = leavings_written)
    missing, inactive = people.values_at(:missing, :inactive).map { |ids| ids.count { written.include?(it) } }
    counts.merge("would_leave" => missing + inactive, "missing" => missing, "inactive" => inactive)
  end

  def sync_correlation_id
    @sync_correlation_id ||= correlation_id.presence || SecureRandom.uuid_v7
  end

  def provider_label = HrisConfig.provider_label(provider_name)

  # Whether this run writes its leavings; a provider that holds them back during a rebuild says no.
  def org_graph_writable? = true

  # Whether this provider may write leavings at all. When it may not, the brake counts nothing.
  def writes_leavings? = true

  # Keyed on the service user too, so reconnecting to another HRIS account
  # never serves the old account's fields.
  def field_catalogue_cache_key
    account = Digest::SHA256.hexdigest(tenant.hris_secrets.service_user_id.to_s).first(16)
    [ "hris", "field_catalogue", tenant.id, provider_name, account, Hris::Field::SHAPE ]
  end

  attr_reader :tenant, :config, :correlation_id
end
