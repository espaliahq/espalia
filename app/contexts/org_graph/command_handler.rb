# frozen_string_literal: true

# Handles commands for Org Graph person aggregates.
#
# Each method loads the person's stream, runs the command, and stores the
# resulting events. Every command names its provider and effective date, and
# is refused unless that provider supplies what it changes: a fact's provider
# is the tenant's setting for its kind, for people who carry that provider's
# external id, and Espalia for anyone else; a membership's is its unit's own.
#
# Each handler names its actor and refuses what {OrgGraphPolicy} doesn't let
# that actor change. See {OrgGraph::Authorization}.
#
# Every command also takes `plan_id:` and `plan_change_id:`, the plan change
# it was applied from, and writes them on each event. See {OrgGraph::PlanReference}.
#
class OrgGraph::CommandHandler
  include OrgGraph::Authorization

  # @param actor [AuthorizationContext, Object] who is acting, checked against
  #   {OrgGraphPolicy}, or {OrgGraph::Authorization::SYSTEM}, which is not
  # @param cause_id [String, nil] shared by every event this handler writes,
  #   as their correlation id: a plan's approval, say. Without one, events
  #   keep the request's.
  # @param repository [OrgGraph::Repository]
  # @raise [ArgumentError] without an actor
  def initialize(actor:, cause_id: nil, repository: OrgGraph::Repository.new)
    @actor = actor!(actor)
    @cause_id = cause_id
    @repository = repository
  end

  # Records a person the Org Graph has not seen before.
  #
  # @param person_id [String] UUID of the person
  # @param upcoming_left_on [Date, nil] a later leaving date the HRIS holds
  #   for someone recorded as left, held as upcoming
  # @param facts [Hash] keywords accepted by {OrgGraph::PersonAggregate#record}
  def record_person(person_id, upcoming_left_on: nil, **facts)
    plan, facts = OrgGraph::PlanReference.extract(facts)
    authorize_structure!
    with_facts(person_id, plan, facts[:provider], *facts.keys) do |person|
      person.record(person_id, **facts)
      hold_upcoming_leaving(person, upcoming_left_on, **facts.slice(:provider, :effective_on)) if upcoming_left_on && facts[:employment_status] == "left"
    end
  end

  # Applies the facts a provider supplies for one person in one load of their
  # stream. A person the Org Graph has not recorded yet is left alone: the
  # first sync records them (story 1.3).
  #
  # @param person_id [String]
  # @param provider [String]
  # @param effective_on [Date, String]
  # @param facts [Hash] keywords accepted by {OrgGraph::PersonAggregate#apply_facts}
  # @return [Integer] how many events were written
  def apply_facts(person_id, provider:, effective_on:, **facts)
    plan, facts = OrgGraph::PlanReference.extract(facts)
    authorize_structure!
    written = 0
    with_facts(person_id, plan, provider, *facts.keys) do |person|
      person.apply_facts(provider:, effective_on:, **facts)
      written = person.unpublished_events.count
    end
    written
  end

  # What a provider's sync calls for each person it returns, in one load of
  # their stream: the first time, it records them with the facts as they
  # stand; after that, it supplies or corrects their start date, moves their
  # status if it differs, then applies each fact that differs. A returner's
  # start date waits until they are back. A leaver's
  # facts are not compared, even while a rehire waits for their start date,
  # so who holds them can't refuse a leaving.
  # A leaving date before the start date contradicts it and is dropped.
  # Nothing is dated after `effective_on`: a leaver is first recorded as
  # leaving on it at the latest, and someone employed keeps their start
  # date when the provider's falls after it.
  # A withheld fact is recorded as it arrives but never compared, because
  # part of it went unread; the person's lock decides which applies.
  #
  # @param person_id [String]
  # @param provider [String]
  # @param effective_on [Date, String] the sync's date
  # @param employment_status [String] "pending", "employed" or "left"
  # @param started_on [Date, String, nil] the start date the provider holds
  # @param left_on [Date, String, nil] the leaving date the provider holds
  # @param left_on_source [String, nil] where a leaving date worked out from
  #   the person's row came from; kept only when they are first recorded
  # @param withheld [Array<String>] fact kinds, such as "site", the provider read only part of
  # @param upcoming_left_on [Date, nil] a later leaving date to hold for
  #   someone first recorded as left on `left_on`; ignored once recorded
  # @param syncing_as [#call, nil] asked once the person's stream is locked,
  #   inside its transaction: the HRIS account the sync runs under
  #   ({Tenant::HrisConnection}), which an upcoming leaving date it records
  #   carries, or false when the sync no longer runs under the settings it
  #   began with, so it records none
  # @param facts [Hash] keywords accepted by {OrgGraph::PersonAggregate#apply_facts}
  # @yieldparam held_left_on [Date, nil] once the events are stored, the leaving
  #   date the stream holds in place of `left_on`, later or earlier, if a return held it
  # @return [Integer] how many events were written
  def sync_person(person_id, provider:, effective_on:, employment_status:, started_on: nil, left_on: nil, left_on_source: nil, withheld: [],
                  upcoming_left_on: nil, syncing_as: nil, **facts)
    plan, facts = OrgGraph::PlanReference.extract(facts)
    authorize_structure!
    written = 0
    held_left_on = nil
    with_facts(person_id, plan, provider, :employment_status) do |person|
      person.check_facts!(facts)
      connection = syncing_as&.call
      records_upcoming = syncing_as.nil? || connection.present?
      connection = nil unless records_upcoming
      if person.recorded?
        was_left = person.left?
        person.change_start_date(started_on, provider:, today: effective_on, reported_status: employment_status) unless was_left
        left_on_refused = drops_leaving_date?(person, left_on, started_on, effective_on)
        left_on = nil if left_on_refused
        person.match_status(employment_status, provider:, effective_on:, started_on:, left_on:, left_on_refused:, records_upcoming:, connection:)
        held_left_on = person.leaving_held_from(left_on, today: effective_on)
        unless person.left?
          facts = facts.reject { |key, _| withheld.include?(OrgGraph::PersonAggregate::FACT_KINDS[key]) }
          ensure_provides!(person_id, provider, *facts.keys)
          person.change_start_date(started_on, provider:, today: effective_on) if was_left
          person.apply_facts(provider:, effective_on:, **facts)
        end
      else
        ensure_provides!(person_id, provider, *facts.keys)
        left_on = nil unless employment_status == "left"
        later_left_on = left_on if left_on.present? && left_on.to_date > effective_on.to_date && !leaves_before_start?(left_on, started_on)
        left_on = effective_on if later_left_on
        later_left_on ||= upcoming_left_on if employment_status == "left" && upcoming_left_on.present? && upcoming_left_on.to_date > effective_on.to_date
        if employment_status == "left" && (left_on.blank? || leaves_before_start?(left_on, started_on))
          left_on, left_on_source = effective_on, "first_recorded"
        end
        left_on_source = nil unless left_on
        person.record(person_id, provider:, effective_on:, employment_status:, started_on:, left_on:, left_on_source:, **facts)
        person.match_status(employment_status, provider:, effective_on:, left_on: later_left_on, records_upcoming:, connection:) if later_left_on
      end
      written = person.unpublished_events.count
    end
    yield held_left_on if block_given?
    written
  end

  # @param person_id [String]
  # @param provider [String]
  # @param effective_on [Date, String] their start date
  def join(person_id, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :employment_status) { |person| person.join(provider:, effective_on:) }
  end

  # @param person_id [String]
  # @param provider [String]
  # @param effective_on [Date, String] their leaving date
  def leave(person_id, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :employment_status) { |person| person.leave(provider:, effective_on:) }
  end

  # What a provider's sync calls for a person it no longer returns; see
  # {OrgGraph::PersonAggregate#leave_when_absent}. Refused only when it would
  # write, so a historic leaver doesn't fail every sync once Espalia holds status.
  #
  # @param person_id [String]
  # @param provider [String]
  # @param effective_on [Date, String] the sync's date
  # @return [Integer] how many events were written
  def record_absence(person_id, provider:, effective_on:)
    authorize_structure!
    written = 0
    with_person(person_id, nil) do |person|
      with_actor_reread { authorize_structure! }
      person.leave_when_absent(provider:, effective_on:)
      written = person.unpublished_events.count
      ensure_provides!(person_id, provider, :employment_status) if written.positive?
    end
    written
  end

  # Writes a person's upcoming leaving date once its day has come; see
  # {OrgGraph::PersonAggregate#apply_upcoming_leaving}. Only
  # {OrgGraph::ApplyUpcomingLeavingsJob} calls this, as the system. The provider
  # that sent the date must still supply the person's status, or the date is
  # dropped as refused.
  #
  # @param person_id [String]
  # @param today [Date] the tenant's day
  # @param connected_as [#call, nil] returns the tenant's HRIS account and
  #   sync switch now ({Tenant::HrisSync}), asked once the person's stream is
  #   locked, so a sync turned off mid-run writes nothing after; see
  #   {OrgGraph::PersonAggregate#apply_upcoming_leaving}. Nil writes, with no account.
  # @return [Symbol, nil] :applied, :refused, :disconnected, or nil when no upcoming date was due
  # @raise [OrgGraph::Authorization::Refused] for any actor but the system
  def apply_upcoming_leaving(person_id, today:, connected_as: nil)
    raise Refused, "Only the hourly job applies upcoming leaving dates" unless system?

    outcome = nil
    with_person(person_id, nil) do |person|
      upcoming = person.upcoming_leaving or next

      sync = connected_as&.call
      outcome = person.apply_upcoming_leaving(today:, connection: sync&.connection, writes: sync.nil? || sync.writes,
                                              provider_holds: provides?(person_id, upcoming[:provider], :employment_status))
    end
    outcome
  end

  # Drops a person's upcoming leaving date once the HRIS that sent it is
  # disconnected or another account is saved. Only
  # {OrgGraph::DropDisconnectedUpcomingLeavingsJob} calls this, as the system.
  #
  # @param person_id [String]
  # @param provider [String] the HRIS whose date to drop
  # @param today [Date] the tenant's day
  # @param connected_as [#call] returns the tenant's HRIS account now
  #   ({Tenant::HrisConnection}), whose date stays, asked once the person's
  #   stream is locked
  # @return [Boolean] whether it dropped one
  # @raise [OrgGraph::Authorization::Refused] for any actor but the system
  def drop_disconnected_upcoming_leaving(person_id, provider:, today:, connected_as:)
    raise Refused, "Only the disconnect job drops upcoming leaving dates" unless system?

    dropped = false
    with_person(person_id, nil) do |person|
      dropped = person.drop_disconnected_upcoming_leaving(provider:, today:, connection: connected_as.call).present?
    end
    dropped
  end

  # Stamps a person's upcoming leaving date with the digest the tenant's HRIS
  # account has after a new API token, while the tenant still has that
  # account. Only {OrgGraph::RestampUpcomingLeavingsJob} calls this.
  #
  # @param person_id [String]
  # @param from [String] the account's digest before the new token
  # @param to [String] its digest after it
  # @param today [Date, String] the tenant's day
  # @param connected_as [#call] returns the tenant's saved {Tenant::HrisConnection}
  # @return [Boolean] whether it stamped one
  # @raise [OrgGraph::Authorization::Refused] for any actor but the system
  def restamp_upcoming_leaving(person_id, from:, to:, today:, connected_as:)
    raise Refused, "Only the restamp job restamps upcoming leaving dates" unless system?

    restamped = false
    with_person(person_id, nil) do |person|
      connection = connected_as.call
      next unless connection&.digest == to

      restamped = person.restamp_upcoming_leaving(from:, today:, connection:).present?
    end
    restamped
  end

  # Records that a leaver's identifiers were erased. Only {OrgGraph::Forgetting}
  # calls this, as the system, inside the transaction that erases them, once
  # it has checked {TenantPolicy#forget_person?} for whoever asked.
  #
  # @param person_id [String]
  # @param options [Hash] keywords accepted by {OrgGraph::PersonAggregate#forget}
  # @raise [OrgGraph::Authorization::Refused] for any actor but the system
  def forget_person(person_id, **options)
    raise Refused, "Only the forgetting step can forget a person" unless system?

    @repository.with_person(person_id, cause_id: @cause_id) { |person| person.forget(**options) }
  end

  # @param person_id [String]
  # @param provider [String]
  # @param effective_on [Date, String] their return date
  def return_to_work(person_id, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :employment_status) { |person| person.return_to_work(provider:, effective_on:) }
  end

  # Who supplies one kind of fact about a person: the HRIS that holds that
  # kind, when it is the one the person came from, and Espalia otherwise.
  #
  # @param kind [String] a value of {OrgGraph::PersonAggregate::FACT_KINDS}
  # @param source [String, nil] the person's `hris_source`, when they carry an external id
  # @param providers [Hash{String => String}] as {OrgGraph::Repository#fact_providers} reads them
  # @return [String]
  def self.holder(kind, source:, providers:)
    holder = providers.fetch(kind, OrgGraph::StructureAggregate::ESPALIA)
    holder == source ? holder : OrgGraph::StructureAggregate::ESPALIA
  end

  # A leaving or return as the Org Graph holds it after {#mark_left} or
  # {#mark_returned}: its date, and whether the call wrote it.
  Marked = Data.define(:on, :changed)

  # A return as {#correct_return} leaves it, with the start date it moved, if any.
  ReturnCorrected = Data.define(:on, :changed, :started_on)

  # Marks someone whose employment status Espalia holds as having left, for
  # an admin or Org Graph editor. It writes the same PersonLeft a sync does,
  # so the same handlers end their access, memberships and cycles. Someone
  # this tenant hasn't recorded yet is recorded first, from their row, as the
  # cut-over would, but only while they are active and carry no HRIS id.
  # Refused in a tenant whose people the Org Graph doesn't hold yet, for the
  # actor themselves, for the last admin, and for a date ahead of today,
  # before their start, or early enough to be forgotten at once.
  #
  # @param person_id [String]
  # @param effective_on [Date] their leaving date
  # @return [Marked] the leaving date now held, and whether this call wrote it
  # @raise [OrgGraph::Authorization::Refused] for an actor without the right
  # @raise [RuntimeError] with the reason, for anything else it refuses
  def mark_left(person_id, effective_on:)
    marking(person_id, leaving: true) do |person, row|
      unless person.recorded?
        raise "They aren't in the Org Graph yet; their next sync records them" if row.external_id.present?
        raise "Their leaving isn't held in the Org Graph, so it can't be changed here" unless row.status == "active"

        facts = OrgGraph::PeopleCutover.row_facts(row, on: today)
        ensure_provides!(person_id, facts[:provider], *facts.keys)
        person.record(person_id, **facts)
      end
      ensure_not_yourself!(row, "You can't mark yourself as left")

      ensure_leaving_date!(person, effective_on)
      # Stands in case the actor's recheck under the lock changes: only that recheck keeps a marking tenant admin admitted.
      raise "This would leave the organisation with no admin. Make someone else an admin first" if row.leaving_ends_every_admin?

      written = person.unpublished_events.count
      person.mark_leaving(provider: ESPALIA, effective_on:, today:, **marker)
      Marked.new(on: person.left_on, changed: person.unpublished_events.count > written)
    end
  end

  # Marks someone {#mark_left} could mark as left, who has left, as back at
  # work. Their access returns, but no token from before their leaving does.
  #
  # @param person_id [String]
  # @param effective_on [Date] their return date
  # @return [Marked] the return date now held
  # @raise [OrgGraph::Authorization::Refused] for an actor without the right
  # @raise [RuntimeError] with the reason, for anything else it refuses
  def mark_returned(person_id, effective_on:)
    marking(person_id) do |person, row|
      ensure_not_yourself!(row, "You can't mark yourself as returned")
      if !person.recorded? && row.status != "active"
        raise "Their leaving isn't held in the Org Graph, so it can't be undone here"
      end
      raise "They haven't left" unless person.recorded? && person.left?
      raise "They left before starting; record them again as a hire" if person.left_before_starting?
      raise "A return date can't be after today, #{today.iso8601}" if effective_on > today
      raise "They left on #{person.left_on.iso8601}, the earliest return date" if person.left_on && effective_on < person.left_on

      # A leaving takes effect the day after its date, so a return on that date waits a day to undo it.
      effective_on = person.left_on + 1 if effective_on == person.left_on
      person.return_to_work(provider: ESPALIA, effective_on:, **marker)
      Marked.new(on: person.status_changed_on, changed: true)
    end
  end

  # Moves the return of someone back at work whose status Espalia holds. It
  # can't go before the leaving it followed, as a correction doesn't cancel a
  # leaving, and the aggregate refuses one that would leave a fact recorded
  # under the return it replaces outside employment. A start held after that
  # leaving is the day they came back, so it moves with the return, unless the
  # return now cancels the leaving and the settle puts back the first start.
  #
  # @param person_id [String]
  # @param effective_on [Date] the corrected return date
  # @param current [Date] the return date the caller read, so a correction made from an older read is refused
  # @return [ReturnCorrected] the return date now held, and the start date it moved
  # @raise [OrgGraph::Authorization::Refused] for an actor without the right
  # @raise [RuntimeError] with the reason, for anything else it refuses
  def correct_return(person_id, effective_on:, current:)
    yourself = "You can't correct your own return"
    marking(person_id, yourself:) do |person, row|
      ensure_not_yourself!(row, yourself)
      raise "They haven't returned, so there's no return to correct" unless person.recorded? && person.since_return?
      raise "Their return is now on #{person.returned_on.iso8601}; read it again before correcting it" if person.returned_on != current
      next ReturnCorrected.new(on: person.returned_on, changed: false, started_on: nil) if effective_on == person.returned_on

      followed = person.leaving_followed
      unless person.return_correctable?
        raise "Their return on #{person.returned_on.iso8601} came before the leaving it followed, on #{followed.iso8601}, " \
              "and cancelled it, so it has no date to correct"
      end
      raise "They left on #{followed.iso8601}, the earliest return date" if followed && effective_on < followed

      effective_on = followed + 1 if effective_on == followed
      next ReturnCorrected.new(on: person.returned_on, changed: false, started_on: nil) if effective_on == person.returned_on
      raise "A return date can't be after today, #{today.iso8601}" if effective_on > today

      start = person.recorded_start
      person.return_to_work(provider: ESPALIA, effective_on:, **marker)
      returned_on = person.status_changed_on
      cancels_leaving = followed && returned_on <= followed + 1
      if followed && !cancels_leaving && start && start > followed && person.recorded_start != returned_on
        person.change_start_date(returned_on, provider: ESPALIA, today:)
      end
      ReturnCorrected.new(on: returned_on, changed: true, started_on: (person.recorded_start if person.recorded_start != start))
    end
  end

  # Corrects the start date of a hire yet to start, or of someone at work who
  # has never left, when Espalia holds their status. History reads no one
  # else's start, so every start this accepts is the start History then shows.
  #
  # @param person_id [String]
  # @param started_on [Date]
  # @param current [Date, nil] the start date the caller read, nil for none, so a correction made from an older read is refused
  # @return [Marked] the start date now held
  # @raise [OrgGraph::Authorization::Refused] for an actor without the right
  # @raise [RuntimeError] with the reason, for anything else it refuses
  def correct_start_date(person_id, started_on:, current:)
    yourself = "You can't change your own start date"
    marking(person_id, yourself:) do |person, row|
      ensure_not_yourself!(row, yourself)
      raise "They aren't held in the Org Graph yet, so their start date can't be changed here" unless person.recorded?
      raise "They left before starting; record them again as a hire" if person.left_before_starting?
      raise "A start date can be corrected only for a hire yet to start, or someone at work who has never left" unless person.start_correctable?

      ensure_start_read!(person, current)
      next Marked.new(on: started_on, changed: false) if started_on == person.recorded_start

      raise "A start date can't be after today, #{today.iso8601}, for someone who has started" if started_on > today && !person.pending?

      before = person.recorded_start
      person.correct_start(started_on, today:)
      Marked.new(on: person.recorded_start, changed: person.recorded_start != before)
    end
  end

  # @param person_id [String]
  # @param title [String, nil]
  def change_title(person_id, title, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :title) { |person| person.change_title(title, provider:, effective_on:) }
  end

  # @param person_id [String]
  # @param level [String, nil] the provider's level, before any framework mapping
  def change_level(person_id, level, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :level) { |person| person.change_level(level, provider:, effective_on:) }
  end

  # @param person_id [String]
  # @param manager_id [String, nil] person_id of the new manager, or nil for none
  def change_manager(person_id, manager_id, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :manager_id) { |person| person.change_manager(manager_id, provider:, effective_on:) }
  end

  # @param person_id [String]
  # @param cost_centre [String, nil]
  def change_cost_centre(person_id, cost_centre, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :cost_centre) { |person| person.change_cost_centre(cost_centre, provider:, effective_on:) }
  end

  # @param person_id [String]
  # @param site [String, nil]
  # @param country [String, nil]
  def change_site(person_id, site:, country:, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :site) { |person| person.change_site(site:, country:, provider:, effective_on:) }
  end

  # @param person_id [String]
  # @param fte [Numeric, nil]
  # @param employment_type [String, nil]
  def change_employment(person_id, fte:, employment_type:, provider:, effective_on:, **plan)
    authorize_structure!
    with_facts(person_id, OrgGraph::PlanReference.new(**plan), provider, :fte) do |person|
      person.change_employment(fte:, employment_type:, provider:, effective_on:)
    end
  end

  # Places a person in a live unit, or changes their terms there.
  #
  # @param person_id [String]
  # @param unit_id [String] a live unit in the tenant's structure
  # @param options [Hash] keywords accepted by {OrgGraph::PersonAggregate#set_membership}
  # @raise [RuntimeError] if the unit does not exist or is retired, or another
  #   provider supplies it
  def set_membership(person_id, unit_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    structure_read do
      authorize_membership!(person_id, unit_id)
      ensure_live_unit!(unit_id)
    end
    with_person(person_id, plan) do |person|
      unit = structure_under_lock do
        # Again under the member's lock, as their manager may have changed meanwhile.
        with_actor_reread { authorize_membership!(person_id, unit_id) }
        ensure_live_unit!(unit_id)
      end
      ensure_provides_unit!(unit, options[:provider], person_id, held: person.membership_provider(unit.id))
      person.set_membership(unit_id, **attributed(options, :set_by_id))
    end
  end

  # Ends a person's membership of one unit. A retired unit's memberships can
  # still be ended; a unit the structure doesn't hold can't be checked, so is refused.
  #
  # @param person_id [String]
  # @param unit_id [String]
  # @param options [Hash] keywords accepted by {OrgGraph::PersonAggregate#end_membership}
  # @raise [RuntimeError] if the structure doesn't hold the unit, or another
  #   provider supplies it than the one ending the membership
  def end_membership(person_id, unit_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    structure_read do
      authorize_membership!(person_id, unit_id)
      existing_unit!(unit_id)
    end
    with_person(person_id, plan) do |person|
      unit = structure_under_lock do
        with_actor_reread { authorize_membership!(person_id, unit_id) }
        existing_unit!(unit_id)
      end
      ensure_provides_unit!(unit, options[:provider], person_id, held: person.membership_provider(unit.id))
      person.end_membership(unit_id, **attributed(options, :ended_by_id))
    end
  end

  # Ends every open membership a person has, as the system does when they
  # leave, and moves the ends an earlier leaving made to this date, never past
  # a unit's retirement. A first leaving has no earlier ends, and a corrected
  # one finds nothing open, so one load of the stream serves both. See
  # {OrgGraph::PersonAggregate#end_memberships} and
  # {OrgGraph::PersonAggregate#move_leaving_ends}.
  #
  # @param person_id [String]
  # @param effective_on [Date, String] the leaving date
  # @raise [ProjectionVersion::Rebuilding] while the structure is rebuilt, if
  #   an end would move later
  # @raise [RuntimeError] if the structure doesn't hold a unit whose end would move later
  def end_memberships(person_id, effective_on:, **plan)
    authorize_structure!
    with_person(person_id, OrgGraph::PlanReference.new(**plan)) do |person|
      with_actor_reread { authorize_structure! }
      person.end_memberships(effective_on:)
      later = person.leaving_ends_moving_later(effective_on:)
      person.move_leaving_ends(effective_on:, retirements: later.empty? ? {} : retirements_under_lock(later))
    end
  end

  # Brings a closed membership's end back to its unit's retirement, as the
  # system does when the unit retires. See
  # {OrgGraph::PersonAggregate#cap_membership_end}.
  #
  # @param person_id [String]
  # @param unit_id [String]
  # @param on [Date, String] the retirement date
  # @param capped_by_id [String] the retirement's event id
  def cap_membership_end(person_id, unit_id, on:, capped_by_id:, **plan)
    authorize_structure!
    with_person(person_id, OrgGraph::PlanReference.new(**plan)) do |person|
      with_actor_reread { authorize_structure! }
      person.cap_membership_end(unit_id, on:, capped_by_id:)
    end
  end

  # Lifts the ends a retirement capped, as changing the retirement back does.
  # Whoever may change the membership may lift them. See
  # {OrgGraph::PersonAggregate#lift_membership_caps}.
  #
  # @param person_id [String]
  # @param unit_id [String]
  # @param capped_by_id [String] the retirement's event id
  # @return [Array<String>] the cap events of the ends that stayed
  def lift_membership_caps(person_id, unit_id, capped_by_id:)
    authorize_membership!(person_id, unit_id)
    kept = []
    with_person(person_id, nil) do |person|
      with_actor_reread { authorize_membership!(person_id, unit_id) }
      kept = person.lift_membership_caps(unit_id, capped_by_id:)
    end
    kept
  end

  # Moves a person's membership to a live unit, keeping its terms.
  #
  # @param person_id [String]
  # @param from_unit_id [String]
  # @param unit_id [String] a live unit in the tenant's structure
  # @param options [Hash] keywords accepted by {OrgGraph::PersonAggregate#move_membership}
  # @raise [RuntimeError] if either unit is missing from the structure, the
  #   destination is retired, the person's stream holds no membership of the
  #   source, or another provider supplies the destination than the one that
  #   supplied the membership
  def move_membership(person_id, from_unit_id, unit_id, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    structure_read do
      authorize_move_membership!(person_id, from_unit_id, unit_id)
      ensure_live_unit!(unit_id)
      existing_unit!(from_unit_id)
    end
    with_person(person_id, plan) do |person|
      unit, from = structure_under_lock do
        with_actor_reread { authorize_move_membership!(person_id, from_unit_id, unit_id) }
        [ ensure_live_unit!(unit_id), existing_unit!(from_unit_id) ]
      end
      provider = person.membership_provider(from.id) or raise "Not a member of this unit"
      next hand_to_espalia(person, person_id, from, unit, provider, options) if hands_to_espalia?(from, unit, provider)

      # Espalia keeps a membership it holds as it moves between one provider's units.
      unless provider == OrgGraph::StructureAggregate::ESPALIA && from.provider == unit.provider
        ensure_provides_unit!(unit, provider, person_id, held: nil)
      end
      person.move_membership(from_unit_id, unit_id, **attributed(options, :moved_by_id))
    end
  end

  # Records that a fact Espalia holds about a person is still true. A
  # membership is confirmed only in a live unit, by whoever may change it; any
  # other fact by whoever may change people's facts.
  #
  # @param person_id [String]
  # @param fact [String, Symbol]
  # @param options [Hash] keywords accepted by {OrgGraph::FactConfirmation#confirm_fact}
  # @raise [RuntimeError] if another provider supplies the fact or the unit,
  #   or the unit is missing or retired, even retired while this waited for its lock
  def confirm_fact(person_id, fact, **options)
    plan, options = OrgGraph::PlanReference.extract(options)
    membership = fact.to_s == OrgGraph::FactConfirmation::MEMBERSHIP
    if membership
      unit = structure_read do
        authorize_membership!(person_id, options[:unit_id])
        ensure_live_unit!(options[:unit_id])
      end
    else
      authorize_structure!
    end
    with_person(person_id, plan) do |person|
      if membership
        unit = structure_under_lock do
          with_actor_reread { authorize_membership!(person_id, unit.id) }
          ensure_live_unit!(unit.id)
        end
        ensure_provides_unit!(unit, OrgGraph::StructureAggregate::ESPALIA, person_id, held: person.membership_provider(unit.id))
      else
        with_actor_reread { authorize_structure! }
        ensure_provides!(person_id, OrgGraph::StructureAggregate::ESPALIA, fact.to_sym)
      end
      person.confirm_fact(fact, **attributed(options, :confirmed_by_id))
    end
  end

  private

  # Every command here shares the structure's lock, taken first, so a unit
  # can't be retired, nor a fact handed to another provider, between the
  # checks and the write. {#forget_person} alone takes only the person's,
  # as the erase has taken the structure's and the person's before it.
  def with_person(person_id, plan, &block)
    @repository.with_person(person_id, plan:, cause_id: @cause_id, share_structure: true, &block)
  end

  # Who supplies each fact can't change while the shared lock is held, so
  # every check inside one command reads the stream once. Every caller needs
  # the right to change people's facts, checked again under the lock.
  def with_facts(person_id, plan, provider, *keys)
    with_person(person_id, plan) do |person|
      with_actor_reread { authorize_structure! }
      outer, @fact_providers = @fact_providers, @repository.fact_providers
      ensure_provides!(person_id, provider, *keys)
      yield person
    ensure
      @fact_providers = outer
    end
  end

  ESPALIA = OrgGraph::StructureAggregate::ESPALIA
  private_constant :ESPALIA

  # The ending each marking writes reaches the last-admin check of the next,
  # as the markings take turns. Every marking checks the right to make it
  # again once it is written, and every leaving of someone active checks the
  # admins again, under the lock a role change holds while it counts admins,
  # so whichever commits second sees the other. A sync or a
  # forgetting can still land beside one, so the same check a sync runs then
  # raises the no-admin issue rather than leaving it unseen.
  #
  # Every check reads admission from people's status, which a rebuild of the
  # people columns rewrites, so a marking refuses while one
  # runs. The guard is a try-lock: it never waits, so it can't close a cycle.
  # It comes before {#lock_markings} so a marking refuses at once rather than
  # queueing behind another, and it holds until the commit.
  #
  # @raise [ProjectionVersion::Rebuilding] while the people columns are rebuilt
  def marking(person_id, leaving: false, yourself: "You can't mark yourself as #{leaving ? "left" : "returned"}")
    authorize_structure!
    raise "This organisation's people aren't held in the Org Graph yet" unless ActsAsTenant.current_tenant.org_graph_people_projected?

    ActiveRecord::Base.transaction do
      ProjectionVersion.unless_rebuilding(OrgGraph::Projections::PeopleColumns::PROJECTION_NAME) do
        lock_markings
        marked = nil
        was_active = false
        with_facts(person_id, OrgGraph::PlanReference.new, ESPALIA, :employment_status) do |person|
          row = Person.find_by(id: person_id) or raise "Person not found"
          raise "This person has been forgotten" if person.forgotten? || row.forgotten?
          with_actor_reread { authorize_marking!(row) }

          was_active = row.status == "active"
          marked = yield person, row
        end
        recheck_under_grants!(person_id, yourself:, leaving: leaving && was_active)
        HrisSyncIssue.check_no_admin
        marked
      end
    end
  end

  # Always the first lock a marking takes, before the structure's, the
  # person's and any login's. Only leavings and returns marked here take it,
  # so it can't close a cycle with any other lock.
  def lock_markings
    key = "tenant-#{ActsAsTenant.current_tenant.id}/org-graph-markings"
    ActiveRecord::Base.connection.execute(ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtextextended(?, 0))", key ]))
  end

  # The grants lock comes after the person's stream, row and logins in the
  # lock order, so it is taken once the marking is written. Every read here
  # starts after the lock is granted, so it sees a role change that committed
  # while this waited, and the person as the write left them. Authorization
  # never reads the person's status, so the write doesn't change its answer.
  # The self check comes first, as it does before the write. A tenant a sync
  # has already left with no admin can still mark its members as left.
  def recheck_under_grants!(person_id, yourself:, leaving:)
    AccountGrants::Repository.new.hold
    row = Person.uncached { Person.find(person_id) }
    ensure_not_yourself!(row, yourself)
    with_actor_reread { authorize_marking!(row) }
    return unless leaving && row.reaches_admin?

    raise "This would leave the organisation with no admin. Make someone else an admin first" unless TenantUser.uncached { TenantUser.admitted_admins.exists? }
  end

  # Who marked a leaving or return: their person, or their login when they have none, with the membership
  # they acted through, or as a platform admin when they had no membership here.
  def marker
    return { marked_by_id: @actor.person.id } if @actor.person

    acting = @actor.tenant_user ? { acting_account_id: @actor.tenant_user.id.to_s } : { as_platform_admin: true }
    { marked_by_user_id: @actor.user&.id, **acting }
  end

  # @return [Date, nil] the leaving a start date can't pass: the one they are away on, or the one their return followed
  def ensure_start_read!(person, current)
    return if person.recorded_start == current
    raise "They no longer have a start date; read it again before correcting it" unless person.recorded_start

    raise "Their start date is now #{person.recorded_start.iso8601}; read it again before correcting it"
  end

  # Yourself is the actor's own person, or anyone whose reached logins
  # include the actor's, so a login with no person carrying their address counts.
  def ensure_not_yourself!(row, refusal)
    raise refusal if row.id == @actor.person&.id || row.reaches_login?(@actor.user)
  end

  # A floor ahead of today leaves no date to send yet, so the refusal names the
  # day a marking can first succeed rather than a date the after-today check refuses.
  def ensure_leaving_date!(person, left_on)
    return if person.repeats_marked_leaving?(left_on)

    forgotten_through = TenantRetentionSetting.forget_left_on_or_before(ActsAsTenant.current_tenant, OrgGraph::Forgetting.run_on(ActsAsTenant.current_tenant))
    forgetting = forgotten_through && [ forgotten_through + 1, "A leaving that early would be forgotten at once; the earliest leaving date is #{(forgotten_through + 1).iso8601}" ]
    floor = person.latest_leaving_floor(forgetting, left_on:)&.first
    raise "No leaving can be recorded until #{floor.iso8601}, the earliest leaving date" if floor && floor > today
    raise "A leaving date can't be after today, #{today.iso8601}" if left_on > today

    person.refuse_early_leaving!(left_on, forgetting)
  end

  def today = ActsAsTenant.current_tenant.today

  # Stamped with the account saved now, read under the lock a settings save
  # takes, so a disconnect that commits after this drops the date. With the
  # sync off, no drop would ever reach it, so none is held.
  def hold_upcoming_leaving(person, left_on, provider:, effective_on:)
    return if provider == ESPALIA

    sync = ActsAsTenant.current_tenant.saved_hris_sync
    person.match_status("left", provider:, effective_on:, left_on:, connection: sync.connection) if sync.writes
  end

  # After a return the stream and the HRIS can each hold the later start, so
  # a leaving is dropped only when it falls before both. For someone employed,
  # the start is the one the aggregate holds the leaving to once it is dated
  # ({OrgGraph::PersonAggregate#start_floor}), so a first sync and a repeat
  # sync of one row agree. A date after the
  # sync's day is kept for someone who has started: a start it falls before
  # is still ahead too. A hire who never started keeps the leaving where the
  # first sync put it.
  def drops_leaving_date?(person, left_on, started_on, effective_on)
    return false if person.left_before_held_start? || !leaves_before_start?(left_on, person.recorded_start)
    return false if !person.left? && !person.pending? && person.returned_on.nil? && !person.leaves_before_start_on_sync?(left_on, today: effective_on)
    return false if person.started? && left_on.to_date > effective_on.to_date

    (person.returned_on.nil? || leaves_before_start?(left_on, started_on)) && !person.before_return?(left_on)
  end

  def leaves_before_start?(left_on, started_on)
    left_on.present? && started_on.present? && left_on.to_date < started_on.to_date
  rescue Date::Error, NoMethodError
    false
  end

  # Reads the structure projection, which is written synchronously with the
  # structure stream, rather than replaying that stream for every person.
  def ensure_live_unit!(unit_id)
    unit = find_unit(unit_id)
    raise "Unit not found" unless unit
    raise "Unit is retired" if unit.retired?

    unit
  end

  def existing_unit!(unit_id) = find_unit(unit_id) || raise("Unit not found")

  # A retire that committed before the shared lock was granted shows here, so
  # no membership lands in a unit it has already emptied.
  def structure_under_lock(&) = structure_read(&)

  # Read as {#structure_under_lock} reads a unit, so a retirement that
  # committed before the lock was granted caps the move. The rebuild guard
  # sits inside the person's lock, where a first leaving never reaches it; it
  # only tries the lock, so it can't wait on a rebuild while holding the person.
  def retirements_under_lock(unit_ids)
    structure_under_lock do
      structure = @repository.load_structure
      unit_ids.to_h do |unit_id|
        retired_on = (find_unit(unit_id) or raise "Unit not found").retired_on
        [ unit_id, retired_on && { on: retired_on, event_id: structure.retirement_id(unit_id) } ]
      end
    end
  end

  # Reads who supplies each fact from the structure stream, whose lock
  # {#with_facts} holds. A provider holds a fact only for people who carry its
  # external id: anyone else, added by hand or with an account, is Espalia's
  # for every fact.
  def ensure_provides!(person_id, provider, *keys)
    kinds = keys.filter_map { |key| OrgGraph::PersonAggregate::FACT_KINDS[key] }.uniq
    return if kinds.empty?

    source = Person.where(id: person_id).where.not(external_id: nil).pick(:hris_source)
    providers = @fact_providers || @repository.fact_providers
    kinds.each do |kind|
      holder = self.class.holder(kind, source:, providers:)
      raise "#{HrisConfig.provider_label(holder)} supplies #{kind}; change it there" unless holder == provider.to_s
    end
  end

  def provides?(person_id, provider, *keys)
    ensure_provides!(person_id, provider, *keys)
    true
  rescue RuntimeError
    false
  end

  def find_unit(unit_id)
    OrgUnit.find_by(id: unit_id.to_s.downcase)
  end

  # Whoever holds a membership of a retired unit may end it, whoever supplies
  # the unit now: handing a level back gives its units to Espalia, and a
  # retirement must still end what the HRIS placed there
  # ([#1246](https://github.com/espaliahq/espalia/issues/1246)).
  # Espalia may place a person the unit's provider does not know, since its
  # sync will never place them; that membership stays Espalia's, and Espalia
  # can still end or move it once the provider comes to know them.
  #
  # `held` is who supplies the membership as the person's stream has it,
  # never org_memberships, which a Members rebuild empties while writes go on
  # ([#170](https://github.com/espaliahq/espalia/issues/170)).
  def ensure_provides_unit!(unit, provider, person_id, held:)
    return if unit.provider == provider.to_s
    return if system? && unit.retired? && held == provider.to_s
    return if provider.to_s == OrgGraph::StructureAggregate::ESPALIA &&
              (held == provider.to_s || !known_to?(unit.provider, person_id))

    raise OrgGraph::ProviderRefused, "#{HrisConfig.provider_label(unit.provider)} supplies this unit; change its members there"
  end

  def may_place?(unit, provider) = unit.provider == provider || provider == OrgGraph::StructureAggregate::ESPALIA

  # Only the system's own close of a retirement hands a membership on, and
  # only out of a unit Espalia supplies now: nobody else ends what an HRIS holds.
  def hands_to_espalia?(from, unit, provider)
    system? && from.retired? && from.provider == OrgGraph::StructureAggregate::ESPALIA && !may_place?(unit, provider)
  end

  # The holder of a retired unit's membership can't place people in the
  # successor, so it ends the membership and Espalia places them there on the
  # same terms: a retirement drops nobody out of every team. The end names the
  # membership's last day, so it falls the day before the place begins, as a
  # move's does, unless the membership last changed on the move's day. Someone
  # who has left, is already in the successor, or ended a membership there
  # after that day is ended on the move's day and not placed, as a move would.
  def hand_to_espalia(person, person_id, from, unit, provider, options)
    options = attributed(options, :moved_by_id)
    moved_by_id = options.delete(:moved_by_id)
    on = Date.iso8601(options.delete(:effective_on).to_s)
    last_day = person.membership_changed_on(from.id) < on ? on - 1 : on
    ended_on = person.membership_ended_on(unit.id)
    placing = !(person.left? || person.membership_provider(unit.id) || (ended_on && ended_on > last_day + 1))
    ensure_provides_unit!(unit, OrgGraph::StructureAggregate::ESPALIA, person_id, held: nil) if placing
    terms = person.membership_terms(from.id)
    person.end_membership(from.id, provider:, ended_by_id: moved_by_id, effective_on: placing ? last_day : on, **options)
    return unless placing

    person.set_membership(unit.id, provider: OrgGraph::StructureAggregate::ESPALIA, **terms, set_by_id: moved_by_id,
                                   effective_on: last_day + 1, **options)
  end

  def known_to?(provider, person_id)
    Person.where(id: person_id, hris_source: provider).where.not(external_id: nil).exists?
  end
end
