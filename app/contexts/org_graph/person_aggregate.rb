# frozen_string_literal: true

# Event-sourced aggregate for one person in the Org Graph.
#
# One RES stream per person: tenant-{tenant_id}/Person-{person_id}. It holds
# operational facts only, keyed by person id. Identifiers (name, email,
# external id) live on the `people` row and never in an event. Each command
# takes the named facts as keywords, so nothing else from a provider's payload
# can reach an event.
#
# A change that matches what the person already holds writes nothing, so a
# sync that finds no difference leaves the stream untouched.
#
class OrgGraph::PersonAggregate
  include Shreddable::AggregateRoot
  prepend OrgGraph::PlanReference::Stamping
  include OrgGraph::FactConfirmation

  PROVIDERS = (HrisConfig::PROVIDERS + %w[espalia]).freeze
  EMPLOYMENT_STATUSES = %w[pending employed left].freeze
  FORGETTING_REASONS = %w[retention request].freeze
  # Where a leaving date worked out from a row came from, best evidence first.
  LEFT_ON_SOURCES = %w[hris_termination_date row_updated first_recorded].freeze
  FACT_KEYS = %i[title level manager_id cost_centre site country fte employment_type].freeze
  private_constant :FACT_KEYS
  FACT_CHANGES = [
    OrgGraph::Events::TitleChanged, OrgGraph::Events::LevelChanged, OrgGraph::Events::ManagerChanged,
    OrgGraph::Events::CostCentreChanged, OrgGraph::Events::SiteChanged, OrgGraph::Events::EmploymentChanged
  ].freeze
  # How the refusal to move a return names each fact recorded under it.
  FACT_NOUNS = {
    OrgGraph::Events::TitleChanged => "a title change", OrgGraph::Events::LevelChanged => "a level change",
    OrgGraph::Events::ManagerChanged => "a manager change", OrgGraph::Events::CostCentreChanged => "a cost centre change",
    OrgGraph::Events::SiteChanged => "a site change", OrgGraph::Events::EmploymentChanged => "an employment change",
    OrgGraph::Events::MembershipSet => "a membership", OrgGraph::Events::MembershipEnded => "the end of a membership",
    OrgGraph::Events::MembershipMoved => "a move between units",
    OrgGraph::Events::MembershipEndMoved => "a change to a membership's last day"
  }.freeze
  RECORDED_FACT_NOUNS = {
    title: "a title", level: "a level", manager_id: "a manager", cost_centre: "a cost centre", site: "a site",
    country: "a country", fte: "an FTE", employment_type: "an employment type"
  }.freeze
  private_constant :RECORDED_FACT_NOUNS
  # The kind of fact each keyword writes, as the provider settings name them
  # ({OrgGraph::StructureAggregate::FACTS}). A keyword missing here would be
  # taken from any provider.
  FACT_KINDS = {
    employment_status: "employment_status", started_on: "employment_status", left_on: "employment_status",
    left_on_source: "employment_status",
    title: "title", level: "level", manager_id: "manager", cost_centre: "cost_centre",
    site: "site", country: "site", fte: "employment", employment_type: "employment"
  }.freeze

  def initialize
    @person_id = nil
    @employment_status = nil
    @last_status_change = nil
    @returns = []
    @return_ends = []
    @withdrawn = []
    @held_ends = []
    @ends_to_return = {}
    @withdrawn_from = nil
    @started_on = nil
    @starts = []
    @hidden_spans = []
    @status_events = []
    @facts_in_spell = []
    @return_id = nil
    @left_on = nil
    @left_on_before = nil
    @left_from = nil
    @fact_points = {}
    @membership_fold = OrgGraph::MembershipFold.new
    @memberships = @membership_fold.memberships
    @membership_ends = @membership_fold.ends
    @periods = @membership_fold.periods
    @leaving_ends = {}
    @carried_ends = Set.new
    @leaving_ids = Set.new
    @caps = {}
    @leaving_cap_ids = Set.new
    @capped = {}
    @forgotten = false
    @upcoming_leaving = nil
  end

  # Records the person for the first time, with the facts as they stood.
  #
  # @param person_id [String] UUID of the person
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] when these facts were observed
  # @param employment_status [String] one of {EMPLOYMENT_STATUSES}
  # @param started_on [Date, String, nil]
  # @param left_on [Date, String, nil]
  # @param left_on_source [String, nil] one of {LEFT_ON_SOURCES}, when the
  #   leaving date was worked out rather than supplied
  # @param title [String, nil]
  # @param level [String, nil]
  # @param manager_id [String, nil] person_id of their manager
  # @param cost_centre [String, nil]
  # @param site [String, nil]
  # @param country [String, nil]
  # @param fte [Numeric, nil] greater than 0 and at most 1
  # @param employment_type [String, nil]
  # @raise [RuntimeError] if already recorded or a fact is invalid
  def record(person_id, provider:, effective_on:, employment_status:, started_on: nil, left_on: nil,
             left_on_source: nil, title: nil, level: nil, manager_id: nil, cost_centre: nil, site: nil, country: nil,
             fte: nil, employment_type: nil)
    raise "Person already recorded" if recorded?
    raise "Person id can't be blank" if person_id.blank?
    raise "Invalid employment status: #{employment_status}" unless EMPLOYMENT_STATUSES.include?(employment_status)

    started_on = normalize_date(started_on, :started_on)
    left_on = normalize_date(left_on, :left_on)
    # Only a first HRIS sync records a leaving before a start; the cut-over records no start.
    if started_on && left_on && left_on < started_on && !(employment_status == "left" && left_on_source == "first_recorded")
      raise "A person can't leave before they start"
    end
    raise "Invalid leaving date source: #{left_on_source}" unless left_on_source.nil? || LEFT_ON_SOURCES.include?(left_on_source)
    raise "A leaving date source needs a leaving date" if left_on_source && left_on.nil?

    @person_id = person_id
    apply(OrgGraph::Events::PersonRecorded.new(data: provenance(provider, effective_on).merge(
      employment_status: employment_status,
      started_on: started_on,
      left_on: left_on,
      **({ left_on_source: } if left_on_source),
      title: label(title),
      level: label(level),
      manager_id: validated_manager(manager_id),
      cost_centre: label(cost_centre),
      site: label(site),
      country: label(country),
      fte: validated_fte(fte),
      employment_type: label(employment_type)
    )))
  end

  # A person who had not yet started has joined.
  #
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] their start date
  # @raise [RuntimeError] unless the person is pending or employed
  def join(provider:, effective_on:)
    move_status(OrgGraph::Events::PersonJoined, to: "employed", from: %w[pending], provider:, effective_on:)
  end

  # A person has left, or a hire who never started has dropped out.
  #
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] their leaving date
  # @param marker [Hash] who marked them as left in Espalia: :marked_by_id, or :marked_by_user_id for an account with no person,
  #   with :acting_account_id or :as_platform_admin
  # @raise [RuntimeError] unless the person has been recorded, or for a date
  #   before {#refuse_early_leaving!} allows, unless it repeats the leaving held
  def leave(provider:, effective_on:, **marker)
    data = provenance(provider, effective_on)
    refuse_early_leaving!(data[:effective_on].to_date) unless repeats_leaving?(data)
    move_status(OrgGraph::Events::PersonLeft, to: "left", from: %w[pending employed], provider:, effective_on:, **marker)
  end

  # A leaving takes effect the next day, so one dated the day before a return
  # replaces it. A sync's return can fall on its own leaving's day, when that
  # leaving is the later floor. The refusal names the latest floor that
  # applies, so the date it names is one the same marking then accepts.
  #
  # @param left_on [Date]
  # @param floors [Array<Array(Date, String), nil>] the caller's own floors, each a date and the refusal naming it
  # @raise [RuntimeError] naming the earliest leaving date, for one before it
  def refuse_early_leaving!(left_on, *floors)
    floor = latest_leaving_floor(*floors, left_on:)
    raise floor.last if floor && left_on < floor.first
  end

  # @param floors [Array<Array(Date, String), nil>] the caller's own floors, as for {#refuse_early_leaving!}
  # @return [Array(Date, String), nil] the floor a leaving date can't go below, and the refusal naming it
  # @param left_on [Date, nil] the date asked for: one that withdraws the latest return isn't held to the start of the spell it opened
  def latest_leaving_floor(*floors, left_on: nil) = leaving_floors(left_on, floors).max_by(&:first)

  # Marks a leaving in Espalia. For someone already left it writes the new
  # date, whether the date held came from a leaving or from their record.
  # A marking on the date already held writes no leaving, but drops any
  # upcoming date, as a marking on another date clears it.
  #
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] their leaving date
  # @param today [Date, String, nil] the tenant's day, which dates a dropped upcoming date
  # @param marker [Hash] who marked them as left, as for {#leave}
  # @raise [RuntimeError] unless the person has been recorded
  def mark_leaving(provider:, effective_on:, today: nil, **marker)
    return leave(provider:, effective_on:, **marker) unless left?

    left_on = provenance(provider, effective_on)[:effective_on]
    refuse_early_leaving!(left_on.to_date) unless repeats_marked_leaving?(left_on.to_date)
    return drop_upcoming_leaving(normalize_date(today || left_on, :effective_on), "marked") if left_on == @left_on

    correct_leaving_date(left_on, provider, **marker)
  end

  # A marking on the date already held writes nothing, so no floor applies to it.
  #
  # @param left_on [Date]
  # @return [Boolean] whether a marking on that date repeats the leaving held
  def repeats_marked_leaving?(left_on) = left? && left_on == self.left_on

  # A person the provider stopped returning has left, from the first sync
  # that missed them. Someone already left, or never recorded, is left alone,
  # since each sync dates the absence afresh and would otherwise move the
  # leaving date.
  #
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] the sync's date
  def leave_when_absent(provider:, effective_on:)
    return unless recorded? && !left?

    effective_on = normalize_date(effective_on, :effective_on)
    leave_on_sync(effective_on, provider:, today: effective_on)
  end

  # Records that a leaver's identifiers have been erased. After it, the
  # stream takes no more events: someone the HRIS shows employed again is a
  # new person. Forgetting someone already forgotten writes nothing.
  #
  # @param effective_on [Date, String] the day of the erasure
  # @param reason [String] one of {FORGETTING_REASONS}
  # @param retention_years [Integer, nil] the tenant's period at the time
  # @param requested_by_id [String, nil] the tenant user who asked, required for a request
  # @raise [RuntimeError] unless the person has left, or if the reason is invalid
  def forget(effective_on:, reason:, retention_years: nil, requested_by_id: nil)
    return if forgotten?

    ensure_recorded!
    raise "Only a person who has left can be forgotten" unless left?
    raise "Invalid reason: #{reason}" unless FORGETTING_REASONS.include?(reason)
    raise "A request needs the person who asked" if reason == "request" && requested_by_id.blank?

    # Leaving ends them, but a failed handler can leave one open, and nothing
    # can end it once they are forgotten.
    end_memberships(effective_on:) if @memberships.any?
    apply(OrgGraph::Events::PersonForgotten.new(data: provenance(OrgGraph::StructureAggregate::ESPALIA, effective_on).merge(
      reason: reason, retention_years: retention_years, requested_by_id: requested_by_id
    )))
  end

  # @return [Boolean] whether the person's identifiers have been erased
  def forgotten? = @forgotten

  # A person who had left is employed again. A return recorded while they are
  # already back replaces the one before it, and settles the start date so
  # History, which folds as though the replaced return was never written,
  # reads the same start.
  #
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] their return date
  # @param marker [Hash] who marked them as returned, as for {#leave}
  # @raise [RuntimeError] unless the person has left or is employed, or if a
  #   later return would leave facts recorded under the one it replaces in a
  #   time the person was away
  def return_to_work(provider:, effective_on:, **marker)
    # No floor here: a sync's return before a leaving still ahead cancels it. Marking and corrections hold theirs in the handler.
    replacing = since_return?
    refuse_stranding_facts!(provider:, effective_on:, **marker) if replacing
    write_return(replacing, provider:, effective_on:, **marker)
  end

  # @param title [String, nil] the new title, or nil for none
  def change_title(title, provider:, effective_on:)
    change(OrgGraph::Events::TitleChanged, provider, effective_on, title: label(title))
  end

  # @param level [String, nil] the provider's level, before any framework mapping
  def change_level(level, provider:, effective_on:)
    change(OrgGraph::Events::LevelChanged, provider, effective_on, level: label(level))
  end

  # @param manager_id [String, nil] person_id of the new manager, or nil for none
  # @raise [RuntimeError] if the person would manage themselves
  def change_manager(manager_id, provider:, effective_on:)
    change(OrgGraph::Events::ManagerChanged, provider, effective_on, manager_id: validated_manager(manager_id))
  end

  # @param cost_centre [String, nil] a label from the provider
  def change_cost_centre(cost_centre, provider:, effective_on:)
    change(OrgGraph::Events::CostCentreChanged, provider, effective_on, cost_centre: label(cost_centre))
  end

  # @param site [String, nil]
  # @param country [String, nil]
  def change_site(site:, country:, provider:, effective_on:)
    change(OrgGraph::Events::SiteChanged, provider, effective_on, site: label(site), country: label(country))
  end

  # @param fte [Numeric, nil] greater than 0 and at most 1
  # @param employment_type [String, nil]
  # @raise [RuntimeError] if fte is out of range
  def change_employment(fte:, employment_type:, provider:, effective_on:)
    change(OrgGraph::Events::EmploymentChanged, provider, effective_on,
      fte: validated_fte(fte), employment_type: label(employment_type))
  end

  # Places the person in a unit, or changes their terms there. Each unit holds
  # one membership per person; the same terms from the same provider write
  # nothing. A hire who has not started yet can be placed ahead of their start.
  # A change may be backdated, but a membership can't start again before the
  # last one in the same unit ended.
  #
  # @param unit_id [String] UUID of a live unit
  # @param allocation [Numeric, nil] greater than 0 and at most 1; nil when unstated
  # @param role [String, nil] the role played in the unit
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String]
  # @param set_by_id [String, nil] person_id of the actor
  # @param changed_back_id [String, nil] the event this changes back
  # @raise [RuntimeError] if the person has left, a value is invalid, or it
  #   would restart before the last membership ended
  def set_membership(unit_id, provider:, effective_on:, allocation: nil, role: nil, set_by_id: nil, changed_back_id: nil)
    ensure_recorded!
    raise "A person who has left can't join a unit" if @employment_status == "left"

    unit_id = validated_unit(unit_id)
    data = provenance(provider, effective_on)
    terms = { allocation: validated_fraction(allocation, "Allocation"), role: label(role) }
    current = @memberships[unit_id]
    return if current && current.slice(:allocation, :role, :provider) == terms.merge(provider: provider) &&
              data[:effective_on] >= current[:changed_on]

    ended_on = @membership_fold.after_change_back(changed_back_id, data[:effective_on]).ends[unit_id]
    if ended_on && data[:effective_on] < ended_on
      raise "A membership can't restart before the last one ended on #{ended_on}"
    end

    apply(OrgGraph::Events::MembershipSet.new(data: data.merge(unit_id: unit_id, **terms,
      set_by_id: set_by_id, changed_back_id: changed_back_id)))
  end

  # Ends the person's membership of one unit.
  #
  # @param unit_id [String]
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] the last day of the membership
  # @param ended_by_id [String, nil] person_id of the actor
  # @param changed_back_id [String, nil]
  # @raise [RuntimeError] if the person is not a member, or it would end
  #   before the membership's last change
  def end_membership(unit_id, provider:, effective_on:, ended_by_id: nil, changed_back_id: nil)
    ensure_recorded!
    unit_id = validated_unit(unit_id)
    membership = @memberships[unit_id]
    raise "Not a member of this unit" unless membership

    data = provenance(provider, effective_on)
    left = @membership_fold.after_change_back(changed_back_id, data[:effective_on]).memberships[unit_id]
    if left && data[:effective_on] < left[:changed_on]
      raise "A membership can't end before its last change on #{left[:changed_on]}"
    end

    apply(OrgGraph::Events::MembershipEnded.new(data: data.merge(unit_id: unit_id,
      ended_by_id: ended_by_id, changed_back_id: changed_back_id)))
  end

  # Ends every open membership, each on `effective_on` or on its last change
  # if later, since none can end before it. Each ends as its own provider.
  #
  # @param effective_on [Date, String]
  def end_memberships(effective_on:)
    ensure_recorded!
    on = normalize_date(effective_on, :effective_on)
    @memberships.to_a.each do |unit_id, membership|
      end_membership(unit_id, provider: membership[:provider], effective_on: [ on, membership[:changed_on].to_s ].max)
    end
  end

  # Moves the ends a leaving made to a corrected leaving date, never before the
  # membership's last change, and never forward past the unit's retirement, as
  # {OrgGraph::SyncHandlers::RetiredUnitMemberships.leaving_on} dates a
  # retirement's end. A retirement only limits how far an end moves forward;
  # one backdated before the end leaves it where it stands. An end moves only
  # when it was written for one of the person's own leavings, so an end that
  # merely looks like one stays put. A leaving that keeps the date held before
  # it, such as a handover to another provider, moves nothing.
  #
  # An end the retirement holds back names it and the day it would have
  # moved to, so changing the retirement back can lift it. A correction that
  # leaves the end at the cap but changes that day writes the end again.
  #
  # @param effective_on [Date, String] the corrected leaving date
  # @param retirements [Hash{String => Hash, nil}] each unit's retirement, as
  #   on: (Date) and event_id:, nil while live
  def move_leaving_ends(effective_on:, retirements: {})
    ensure_recorded!
    return unless left?

    on = normalize_date(effective_on, :effective_on)
    return_ends_moved(retirements)
    return if on == @left_on_before

    own_leaving_ends.each do |unit_id, ends|
      retirement = retirements[unit_id]
      cap = retirement && [ retirement[:on], ends[:ended_on] ].max.iso8601
      wanted = [ on, ends[:last_change].iso8601 ].max
      moved_on = [ wanted, cap ].compact.min
      held = cap && wanted > cap ? { capped_by_id: retirement[:event_id], uncapped_on: wanted } : {}
      next if moved_on == ends[:ended_on].iso8601 && held == cap_pair(unit_id)

      apply(OrgGraph::Events::MembershipEndMoved.new(data: provenance(@leaving_ends.dig(unit_id, :provider), moved_on)
        .merge(unit_id: unit_id, was_on: ends[:ended_on].iso8601, period_entered_by: entered_by(unit_id, ends[:ended_on]), **held)))
    end
  end

  # Brings the end of each membership of the unit that closed after its
  # retirement back to the retirement, or to the day that membership last
  # changed if later, as
  # {OrgGraph::SyncHandlers::RetiredUnitMemberships.leaving_on} dates the end
  # of an open one. A forgotten person's stream takes nothing.
  #
  # @param unit_id [String]
  # @param on [Date, String] the retirement date
  # @param capped_by_id [String] the retirement's event id
  def cap_membership_end(unit_id, on:, capped_by_id:)
    return if forgotten?

    ensure_recorded!
    unit_id = validated_unit(unit_id)
    return if @memberships.key?(unit_id)

    on = normalize_date(on, :effective_on)
    @periods.fetch(unit_id, []).map(&:dup).each do |period|
      capped_on = [ on, period[:changed_on] ].max
      next unless capped_on < period[:last]

      apply(OrgGraph::Events::MembershipEndMoved.new(data: provenance(period[:provider], capped_on)
        .merge(unit_id: unit_id, was_on: period[:last], period_entered_by: entered_by(unit_id, period[:last], period[:entered_by]),
               capped_by_id: capped_by_id, uncapped_on: period[:last])))
    end
  end

  # The ends the retirement capped that {#lift_membership_caps} would leave,
  # read without writing, so a change back can say beforehand how many stay
  # where they are. An end that moved since its cap is one of them.
  #
  # @param unit_id [String]
  # @param capped_by_id [String] the retirement's event id
  # @return [Array<String>] the latest cap event the retirement wrote for each of those ends
  def caps_kept(unit_id, capped_by_id:)
    unit_id = unit_id.to_s.downcase
    live = held_caps(unit_id, capped_by_id).to_h
    capped_by(unit_id, capped_by_id).reject { |period, _cap_id| live[period] && lifts?(unit_id, period, live[period]) }.values
  end

  # @param unit_id [String]
  # @param capped_by_id [String] the retirement's event id
  # @return [Array<String>] the latest cap event the retirement wrote for each end it capped
  def latest_caps(unit_id, capped_by_id:) = capped_by(unit_id.to_s.downcase, capped_by_id).values

  # Moves each end the retirement capped to where it would have stood without
  # it: the day its cap names, no later than the day before the person's
  # return, the day they joined the unit again, or, for their latest
  # membership, the leaving date now held. An end that changed since the cap,
  # or that would not move later, stays, as do a forgotten person's.
  #
  # @param unit_id [String]
  # @param capped_by_id [String] the retirement's event id
  # @return [Array<String>] as {#caps_kept}, for the ends that stayed
  def lift_membership_caps(unit_id, capped_by_id:)
    kept = caps_kept(unit_id, capped_by_id:)
    return kept if forgotten?

    ensure_recorded!
    unit_id = validated_unit(unit_id)
    held_caps(unit_id, capped_by_id).each do |period, cap|
      next unless lifts?(unit_id, period, cap)

      apply(OrgGraph::Events::MembershipEndMoved.new(data: provenance(cap[:provider], lift_target(unit_id, period, cap))
        .merge(unit_id: unit_id, was_on: cap[:on], period_entered_by: entered_by(unit_id, cap[:on], period.last),
               changed_back_id: cap[:cap_id])))
    end
    kept
  end

  # Moves the person's membership of one unit to another, keeping its terms
  # and when it began, since the destination carries on from the unit they
  # were in. A person already in the destination keeps that membership, and a
  # person who has left can't join one, so in either case the membership they
  # had ends instead.
  #
  # @param from_unit_id [String] a unit they are a member of
  # @param unit_id [String] the live unit they move to
  # @param effective_on [Date, String]
  # @param moved_by_id [String, nil] person_id of the actor
  # @param changed_back_id [String, nil]
  # @raise [RuntimeError] if the person is not a member, or it would move before it began
  def move_membership(from_unit_id, unit_id, effective_on:, moved_by_id: nil, changed_back_id: nil)
    ensure_recorded!
    from_unit_id = validated_unit(from_unit_id)
    unit_id = validated_unit(unit_id)
    membership = @memberships[from_unit_id]
    raise "Not a member of this unit" unless membership
    raise "A membership can't move to the unit it is in" if from_unit_id == unit_id

    if @memberships.key?(unit_id) || @employment_status == "left"
      return end_membership(from_unit_id, provider: membership[:provider], effective_on:, ended_by_id: moved_by_id,
                                          changed_back_id:)
    end

    data = provenance(membership[:provider], effective_on)
    raise "A membership can't move before it begins" if data[:effective_on] < membership[:since]
    if data[:effective_on] < membership[:changed_on]
      raise "A membership can't move before its last change on #{membership[:changed_on]}"
    end
    ended_on = @membership_ends[unit_id]
    if ended_on && data[:effective_on] < ended_on
      raise "A membership can't restart before the last one ended on #{ended_on}"
    end

    apply(OrgGraph::Events::MembershipMoved.new(data: data.merge(from_unit_id: from_unit_id, unit_id: unit_id,
      **membership.slice(:allocation, :role), moved_by_id: moved_by_id,
      changed_back_id: changed_back_id)))
  end

  # @param unit_id [String]
  # @return [String, nil] who supplies the person's open membership of the
  #   unit, or nil when they are not in it
  def membership_provider(unit_id) = @memberships.dig(unit_id.to_s.downcase, :provider)

  # @param unit_id [String]
  # @return [Hash] the allocation and role of the person's open membership of
  #   the unit, empty when they are not in it
  def membership_terms(unit_id) = @memberships.fetch(unit_id.to_s.downcase, {}).slice(:allocation, :role)

  # @param unit_id [String]
  # @return [Date, nil] the last day of the person's last ended membership of the unit
  def membership_ended_on(unit_id) = @membership_ends[unit_id.to_s.downcase]&.then { Date.iso8601(it.to_s) }

  # @param unit_id [String]
  # @return [Date, nil] the latest date a change to this membership took
  #   effect, which a backdated change leaves in place
  def membership_changed_on(unit_id)
    changed_on = @memberships.dig(unit_id.to_s.downcase, :changed_on)
    changed_on && Date.iso8601(changed_on.to_s)
  end

  # The memberships the person's leaving ended, which a correction to the
  # leaving date may move.
  #
  # @return [Hash{String => Hash}] unit_id => ended_on, the membership's last
  #   day, and last_change, the day before which its end can't move
  def leaving_ends
    @leaving_ends.to_h do |unit_id, held|
      [ unit_id, { ended_on: Date.iso8601(@membership_ends.fetch(unit_id)), last_change: Date.iso8601(held[:last_change]) } ]
    end
  end

  # The units whose leaving-made end a correction to this date would move
  # later, the only moves a unit's retirement can cap.
  #
  # @param effective_on [Date, String] the corrected leaving date
  # @return [Array<String>] unit ids
  def leaving_ends_moving_later(effective_on:)
    on = normalize_date(effective_on, :effective_on)
    returning = @ends_to_return.select { |unit_id, back| @membership_ends[unit_id]&.then { back[:on] > it } }.keys
    return returning if !left? || on == @left_on_before

    own_leaving_ends.select { |_unit_id, ends| [ Date.iso8601(on), ends[:last_change] ].max > ends[:ended_on] }.keys | returning
  end

  # The day {#fact} reads when given none, which the Person Development feed
  # places people by. {OrgGraph::PersonLevels} reads the same day so the HRIS
  # page shows the level the feed applies. It is the tenant's day, the day the
  # HRIS sync dates what it writes.
  #
  # @return [Date]
  def self.fact_day = Tenant.today

  # @param key [Symbol, String] one of the person facts, such as :cost_centre
  # @param on [Date, String] the day to read it for
  # @return [Object, nil] what the Org Graph holds for it that day
  def fact(key, on: self.class.fact_day)
    fact_point(key.to_sym, normalize_date(on, :on))&.value
  end

  # @param key [Symbol, String] one of the person facts
  # @param on [Date, String] the day to read it for
  # @return [String, nil] who supplied the value in force that day, blank
  #   included; nil when no provider has supplied one, such as a fact the
  #   person was recorded without
  def fact_supplier(key, on: self.class.fact_day)
    point = fact_point(key.to_sym, normalize_date(on, :on))
    point.provider if point&.supplied
  end

  # @return [Boolean] whether the Org Graph has seen this person yet
  def recorded?
    !@employment_status.nil?
  end

  # Applies the facts a provider supplies, writing one event for each that
  # differs. A fact left out is not compared, so a provider that does not
  # supply a fact never clears it. A person not yet recorded writes nothing,
  # once the facts have been checked.
  #
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String]
  # @param facts [Hash] any of :title, :level, :manager_id, :cost_centre,
  #   :site with :country, and :fte with :employment_type
  # @raise [ArgumentError] for a fact it does not name, or half a pair
  def apply_facts(provider:, effective_on:, **facts)
    check_facts!(facts)
    return unless recorded?

    when_given = { provider:, effective_on: }
    change_title(facts[:title], **when_given) if facts.key?(:title)
    change_level(facts[:level], **when_given) if facts.key?(:level)
    change_manager(facts[:manager_id], **when_given) if facts.key?(:manager_id)
    change_cost_centre(facts[:cost_centre], **when_given) if facts.key?(:cost_centre)
    change_site(**pair(facts, :site, :country), **when_given) if facts.key?(:site) || facts.key?(:country)
    change_employment(**pair(facts, :fte, :employment_type), **when_given) if facts.key?(:fte) || facts.key?(:employment_type)
  end

  # Moves a recorded person to the status a provider reports, for a provider
  # that gives the status without a status-change date. One that matches
  # writes nothing, so a repeat sync never moves the date of the last change.
  # A join is effective on the start date and a leaving on the termination
  # date when the provider holds them, else on `effective_on`. A return is
  # effective on the start date only when it falls after the leaving, since
  # a returner's provider may still hold the first start. No status change is
  # dated after `effective_on`; a leaving the provider dates later is written
  # by the first sync on or after that date. An employed person whose
  # leaving falls before a start still ahead, such as a returner whose later
  # start is held, leaves on `effective_on`; a provider date after it waits
  # as an upcoming date and is written on its day. A hire who never started
  # leaves on `effective_on` and stays there when the provider's date falls
  # before their start. A leaver whose termination date
  # changes gets a PersonLeft on that date once it has come. A later date,
  # sent with the leaving or after it, waits until then
  # ({#apply_upcoming_leaving}). A
  # reported `pending` never moves someone back from employed, nor a leaver
  # back before a rehire starts, nor joins a hire whose recorded start is
  # still ahead when the provider sends none. For a leaver reported
  # `pending`, a rehire's row counts only for a later date that falls before
  # the reported start: see {#settles_from?}.
  #
  # @param employment_status [String] one of {EMPLOYMENT_STATUSES}
  # @param provider [String] one of {PROVIDERS}
  # @param effective_on [Date, String] the sync's date
  # @param started_on [Date, String, nil]
  # @param left_on [Date, String, nil]
  # @param left_on_refused [Boolean] whether the provider sent a leaving date
  #   the command handler ruled out, which drops an upcoming date as any other
  #   date the sync doesn't carry forward does
  # @param records_upcoming [Boolean] false when the sync no longer runs under
  #   the settings it began with, so it records no upcoming date
  # @param connection [Tenant::HrisConnection, nil] the HRIS account the sync
  #   runs under, whose digest an upcoming date it records carries
  def match_status(employment_status, provider:, effective_on:, started_on: nil, left_on: nil, left_on_refused: false,
                   records_upcoming: true, connection: nil)
    raise "This person has been forgotten" if forgotten?

    today = normalize_date(effective_on, :effective_on)
    left_on = normalize_date(left_on, :left_on)

    if left? && employment_status.in?([ "left", "pending" ])
      settle_leaving_date(left_on, provider:, today:, records_upcoming:, connection:) if left_on && settles_from?(employment_status, left_on, started_on, today)
      drop_upcoming_leaving(today, "superseded") if left_on_refused
    end
    return if employment_status == @employment_status

    case employment_status
    when "pending" then nil
    when "left"
      leave_on_sync(left_on || today, provider:, today:)
      settle_leaving_date(left_on, provider:, today:, records_upcoming:, connection:) if left? && left_on && left_on > today
    when "employed"
      if @employment_status == "pending"
        return if started_on.blank? && @started_on && @started_on > today

        join(provider:, effective_on: [ normalize_date(started_on, :started_on) || @started_on || today, today ].min)
      else
        return_to_work(provider:, effective_on: [ return_date(started_on) || today, today ].min)
      end
    else raise "Can't move from #{@employment_status} to #{employment_status}"
    end
  end

  # A leaving date a provider sent before its day, which the stream holds for
  # that day ({#apply_upcoming_leaving}).
  #
  # @return [Hash{Symbol => Object}, nil] `left_on` and `upcoming_since` as dates, and the `provider` that sent it
  def upcoming_leaving
    return unless @upcoming_leaving

    { left_on: @upcoming_leaving[:left_on].to_date, provider: @upcoming_leaving[:provider], upcoming_since: @upcoming_leaving[:upcoming_since].to_date }
  end

  # Writes an upcoming leaving date once its day has come, as the correction the
  # sync would have made had it seen the date that day. The `PersonLeft`
  # carries the day it arrived. A date the provider can no longer write,
  # or one a floor rules out, is dropped as refused rather than written.
  #
  # @param today [Date, String] the tenant's day
  # @param provider_holds [Boolean] whether the upcoming date's provider still
  #   supplies this person's status, which only the command handler can read
  # @param connection [Tenant::HrisConnection, nil] the tenant's HRIS account
  #   now. A date another account sent is dropped as disconnected; one that
  #   carries no account counts as the current one's.
  # @param writes [Boolean] false while the tenant's HRIS sync is off: the
  #   date is dropped as refused only once its provider no longer holds, and
  #   otherwise waits
  # @return [Symbol, nil] :applied, :refused, :disconnected, or nil when no upcoming date is due or written
  def apply_upcoming_leaving(today:, provider_holds: true, connection: nil, writes: true)
    return if forgotten? || !left? || !@upcoming_leaving

    today = normalize_date(today, :effective_on)
    left_on = @upcoming_leaving[:left_on]
    return if left_on > today
    return provider_holds ? nil : refuse_upcoming_leaving(today) unless writes

    sent_by = @upcoming_leaving[:connection_digest]
    if sent_by && !connection&.names?(sent_by)
      drop_upcoming_leaving(today, "disconnected")
      return :disconnected
    end

    return refuse_upcoming_leaving(today) unless provider_holds && !earlier_before_first_start?(left_on) && !before_start?(left_on) && !before_return?(left_on)

    correct_leaving_date(left_on, @upcoming_leaving[:provider], upcoming_since: @upcoming_leaving[:upcoming_since])
    :applied
  end

  # Drops an upcoming date the given HRIS sent, unless the account the tenant
  # has now sent it ({OrgGraph::DropDisconnectedUpcomingLeavingsJob}).
  #
  # @param provider [String]
  # @param today [Date, String] the tenant's day
  # @param connection [Tenant::HrisConnection] the tenant's HRIS account now
  # @return [Object, nil] nil when there was nothing to drop
  def drop_disconnected_upcoming_leaving(provider:, today:, connection:)
    return unless @upcoming_leaving && @upcoming_leaving[:provider] == provider
    return if connection.names?(@upcoming_leaving[:connection_digest])

    drop_upcoming_leaving(normalize_date(today, :effective_on), "disconnected")
  end

  # Stamps an upcoming date the account sent under the digest it had before a
  # new API token with the digest it has now, keeping the day the date first
  # arrived ({OrgGraph::RestampUpcomingLeavingsJob}).
  #
  # @param from [String] the digest the account had before the new token
  # @param today [Date, String] the tenant's day
  # @param connection [Tenant::HrisConnection] the tenant's HRIS account now
  # @return [Object, nil] nil when there was nothing to stamp
  def restamp_upcoming_leaving(from:, today:, connection:)
    return unless @upcoming_leaving && from.present? && @upcoming_leaving[:connection_digest] == from
    return if from == connection.digest

    data = provenance(@upcoming_leaving[:provider], today).merge(@upcoming_leaving.slice(:left_on, :upcoming_since), connection_digest: connection.digest)
    apply(OrgGraph::Events::UpcomingLeavingDateRecorded.new(data:))
  end

  # @return [Boolean] whether the person has left
  def left?
    @employment_status == "left"
  end

  # @return [Boolean] whether they are a hire yet to start
  def pending? = @employment_status == "pending"

  # @return [Boolean] whether they are back at work on a return, which a later return would replace
  def since_return? = @employment_status == "employed" && @last_status_change&.first == OrgGraph::Events::PersonReturned

  # @return [Boolean] whether History reads the start this stream holds: a
  #   hire's from the day they join, and the start of someone at work who has
  #   never left. Anyone else's is an earlier spell's, which History never reads.
  def start_correctable? = pending? || (@employment_status == "employed" && !since_return? && times_away.empty?)

  # @return [Date, nil] the latest start the stream holds: for someone away,
  #   one recorded since they left, which the next spell takes on their return
  def recorded_start = @started_on&.then { it.to_date }

  # @return [Date, nil] the start of their latest time at work as History
  #   shows it: for someone away, the start of the spell their leaving closed,
  #   which a start recorded since doesn't move
  def shown_start = shown_spell_start(@status_events)

  # @return [Boolean] whether they had started work, or had before they left.
  #   A hire who never started may drop out on any date.
  def started? = @employment_status == "employed" || @left_from == "employed"

  # @return [Boolean] whether a leaving must fall on or after their start date:
  #   for anyone but a hire yet to start, or one who left before starting.
  #   Someone first recorded as left counts as having started.
  def leaves_after_start? = @employment_status != "pending" && !left_before_starting? && !left_before_held_start?

  # @return [Date, nil] the start date no leaving may fall before, for anyone
  #   who {#leaves_after_start?}. Someone away with a start recorded since their
  #   leaving is held to the start of the spell it closed, as History shows it.
  # @param as_left_on [Date, String, nil] judge the floor as if they had already
  #   left on this date, from left_from, as a sync's leaving is about to be
  #   dated; by default, the leaving the stream holds
  # @param left_from [String, nil] the status that leaving closed
  def start_floor(as_left_on: (@left_on if left?), left_from: @left_from)
    as_left_on = as_left_on&.to_date
    return if as_left_on ? left_from == "pending" : @employment_status == "pending"
    return recorded_start unless as_left_on && left_from == "employed" && recorded_start && as_left_on < recorded_start

    shown_start&.then { it if it <= as_left_on }
  end

  # @return [Boolean] whether they left as a hire who never started
  def left_before_starting? = left? && @left_from == "pending"

  # @return [Boolean] whether they left while employed, before a start their
  #   stream still holds (see {#leave_on_sync}). That start can't bind a
  #   correction to the leaving.
  def left_before_held_start? = left? && @left_from == "employed" && @started_on && @left_on && @left_on < @started_on

  # A sync's floor is the return itself, or the leaving a withdrawn return had
  # followed while it binds a marking too: only a marking may replace a return
  # with the day before it.
  #
  # @param left_on [Date] a leaving date a provider sent
  # @return [Boolean] whether it comes before that floor
  def before_return?(left_on)
    left_on = left_on.to_date
    (returned_on.present? && left_on < returned_on) || (withdrawn_floor.present? && left_on < withdrawn_floor) ||
      restored_too_early?(left_on)
  end

  def restored_too_early?(left_on) = restore_floor(left_on)&.then { left_on < it.last } || false

  # @param left_on [Date] a leaving date a provider sent for someone employed
  # @param today [Date] the sync's date
  # @return [Boolean] whether it falls before the start the leaving would be
  #   held to once the sync dates it ({#start_floor})
  def leaves_before_start_on_sync?(left_on, today:) = before_start?(left_on, as_left_on: today, left_from: "employed")

  # @return [Date, nil] their latest leaving date, as the stream holds it
  def left_on = @left_on&.then { it.to_date }

  # @return [Date, nil] their latest return that no later leaving replaced, which no later leaving may precede
  def returned_on = @returns.last&.first&.then { it.to_date }

  # @return [Date, nil] the leaving that the return their latest leaving
  #   withdrew had followed, which a sync's leaving can't precede.
  def withdrawn_from = @withdrawn_from&.then { it.to_date }

  # A sync holds a leaving at or after the latest return, and at or after
  # the start a return left binding it ({#start_floor}): a date before either
  # comes only from a marking. Nor does it bring a withdrawn return back
  # inside its time back, so there it keeps the earlier leaving that withdrew it.
  #
  # @param sent [Date, String, nil] the leaving date a provider sent
  # @param today [Date, String] the sync's date
  # @return [Date, nil] the leaving date the stream holds in place of `sent`: later than it, or earlier
  #   inside a withdrawn return's time back
  def leaving_held_from(sent, today:)
    sent = normalize_date(sent, :left_on)&.to_date
    return unless left? && sent && sent <= normalize_date(today, :effective_on).to_date
    return unless before_return?(sent) || (standing_returned_on && start_floor && sent < start_floor)

    left_on if sent < left_on || restored_too_early?(sent)
  end

  # @return [Date, nil] the leaving their latest standing return followed, which a leaving can't go before
  def return_followed = standing_return&.last&.then { it.to_date }

  # @return [Date, nil] the leaving their latest return followed, as written,
  #   which a correction of that return can't go before. A sync's return dated
  #   before a leaving still ahead keeps that leaving, so it can't be corrected
  #   back past it.
  def leaving_followed = @returns.last&.last&.then { it.to_date }

  # @return [Boolean] whether they are back at work on a return that can be
  #   corrected. A sync's return dated before a leaving still ahead cancelled
  #   that leaving, so it holds no date a correction could move until that
  #   leaving's date has passed, when a correction to it or later is a return after it.
  def return_correctable?
    since_return? && (!before_its_leaving?(@returns.last) || leaving_followed < self.class.fact_day)
  end

  # @return [Array<Array(Date, Date)>] each standing return's time away, as [leaving, return], oldest first
  def times_away = standing_returns.filter_map { |on, left| [ left.to_date, on.to_date ] if left }

  # @return [Date, nil] the date of their latest leaving or return
  def status_changed_on = @last_status_change&.last&.first&.then { it.to_date }

  # Espalia's correction of a start History reads ({#start_correctable?}). A
  # later start can't leave a fact recorded under the current one outside
  # employment, as a corrected return can't. A hire yet to start is not
  # checked: facts before their start are what a pending hire is.
  #
  # @param started_on [Date, String]
  # @param today [Date, String]
  # @raise [RuntimeError] naming the earliest fact the start would leave out
  def correct_start(started_on, today:)
    start = OrgGraph::Events::StartDateChanged.new(data: provenance(OrgGraph::StructureAggregate::ESPALIA, started_on).merge(
      started_on: normalize_date(started_on, :started_on)
    ))
    on, fact = fact_stranded_by(start) unless pending?
    raise "Can't change the start date to #{start.data[:started_on]}: #{fact} on #{on} was recorded under the current start" if fact

    change_start_date(started_on, provider: OrgGraph::StructureAggregate::ESPALIA, today:)
  end

  # Supplies or corrects the start date of someone already recorded. Blank or
  # unchanged writes nothing, nor does a start after `today` for someone
  # employed or reported employed: a hire yet to start may have one, but not
  # someone already at work. Once a corrected return has settled the start,
  # a start before a time away History still reads would undo it: an HRIS
  # resending its start writes nothing, and Espalia refuses one.
  #
  # @param started_on [Date, String, nil]
  # @param provider [String] one of {PROVIDERS}
  # @param today [Date, String] the sync's date
  # @param reported_status [String, nil] the status the same sync reports
  # @raise [RuntimeError] for a start Espalia supplies that would leave a fact
  #   recorded under a corrected return out of employment
  def change_start_date(started_on, provider:, today:, reported_status: nil)
    ensure_recorded!
    started_on = normalize_date(started_on, :started_on)
    return if started_on.nil? || started_on == @started_on
    return if [ @employment_status, reported_status ].include?("employed") && started_on > normalize_date(today, :today)
    start = OrgGraph::Events::StartDateChanged.new(data: provenance(provider, started_on).merge(started_on:))
    held = since_return? && (!in_spell?(started_on.to_s) || (settled_return? && started_on.to_s > @returns.last.first))
    stranded = fact_stranded_by(start) if settled_return? && !held
    return refuse_start!(start, stranded) if held || stranded

    apply(start)
  end

  # @param facts [Hash] the keywords {#apply_facts} takes besides provenance
  # @raise [ArgumentError] for a fact it does not name, or half a pair
  def check_facts!(facts)
    unknown = facts.keys - FACT_KEYS
    raise ArgumentError, "Unknown facts: #{unknown.join(", ")}" if unknown.any?
    pair(facts, :site, :country) if facts.key?(:site) || facts.key?(:country)
    pair(facts, :fte, :employment_type) if facts.key?(:fte) || facts.key?(:employment_type)
  end

  protected

  # @return [Array<RubyEventStore::Event>] the status events {#refuse_stranding_facts!} folds on a trial copy
  def status_events = @status_events

  private

  def cap_pair(unit_id) = latest_cap(unit_id)&.slice(:capped_by_id, :uncapped_on) || {}

  def latest_cap(unit_id)
    latest = @periods[unit_id]&.last
    @caps.dig(unit_id, period_key(latest)) if latest
  end

  # A move into a unit carries the start of the unit left, so two periods of
  # one unit can share a start; the event that brought the person in can't.
  def period_key(period) = period.values_at(:entered_on, :entered_by)

  # The event that began the ended period an end move names, which it must
  # name rather than leave to its last day: two periods of a unit can end on one day.
  def entered_by(unit_id, last, named = nil)
    last = last.to_s
    period = @periods.fetch(unit_id, []).reverse.find { it[:last] == last && (named.nil? || it[:entered_by] == named) }
    period&.fetch(:entered_by, nil) || raise("Can't name the period of #{unit_id} whose end moves from #{last}")
  end

  # Ordered as the periods are, so ends are lifted oldest first.
  def held_caps(unit_id, capped_by_id)
    caps = @caps.fetch(unit_id, {})
    @periods.fetch(unit_id, []).filter_map do |period|
      cap = caps[period_key(period)]
      [ period_key(period), cap ] if cap && cap[:capped_by_id] == capped_by_id && cap[:on] == period[:last]
    end
  end

  # Each period => the latest cap the retirement wrote for its end, whether
  # or not the end moved since.
  def capped_by(unit_id, capped_by_id)
    @capped.fetch(unit_id, {}).filter_map { |period, caps| [ period, caps[capped_by_id] ] if caps.key?(capped_by_id) }
           .sort_by(&:first).to_h
  end

  def lifts?(unit_id, period, cap) = !forgotten? && lift_target(unit_id, period, cap) > cap[:on]

  def lift_target(unit_id, period, cap)
    periods = @periods.fetch(unit_id, [])
    later = periods.drop_while { period_key(it) != period }.drop(1)
    next_entry = later.first&.fetch(:entered_on) || @memberships.dig(unit_id, :entered_on)
    owned = later.empty? && own_leaving_ends.key?(unit_id)
    bounds = [ cap[:uncapped_on] ]
    bounds << [ @left_on.to_s, @leaving_ends.dig(unit_id, :last_change) ].max if owned
    bounds << day_before(returned_on) if returned_on && returned_on.iso8601 > cap[:on] && !(owned && left? && @left_on.to_s >= returned_on.iso8601)
    bounds << next_entry.to_s if next_entry
    bounds.min
  end

  def day_before(on) = (Date.iso8601(on.to_s) - 1).iso8601

  def own_leaving_ends
    leaving_ends.select { |unit_id, _ends| @leaving_ids.include?(@leaving_ends.dig(unit_id, :caused_by)) && @held_ends.exclude?(unit_id) }
  end

  # Never past a unit's retirement, as {#move_leaving_ends} holds a correction.
  def return_ends_moved(retirements)
    @ends_to_return.dup.each do |unit_id, back|
      was_on = @membership_ends[unit_id]
      retirement = retirements[unit_id]
      cap = retirement && [ retirement[:on], Date.iso8601(was_on) ].max.iso8601 if was_on
      moved_on = [ back[:on], cap ].compact.min
      held = cap && back[:on] > cap ? { capped_by_id: retirement[:event_id], uncapped_on: back[:on] } : {}
      next @ends_to_return.delete(unit_id) if was_on.nil? || (was_on == moved_on && held == cap_pair(unit_id))

      apply(OrgGraph::Events::MembershipEndMoved.new(data: provenance(back[:provider], moved_on)
        .merge(unit_id:, was_on:, period_entered_by: entered_by(unit_id, Date.iso8601(was_on)), **held)))
    end
  end

  def touch_return_ends(units) = return_ends_held.each { it[:touched].merge(units) }

  # A retirement's cap marks its unit by the cap's own event, so that cap's
  # change back can take its mark away and leave any other.
  def mark_capped(unit_id, cap_id) = return_ends_held.each { (it[:capped] ||= {})[cap_id] = unit_id }

  def unmark_capped(cap_id) = return_ends_held.each { it[:capped]&.delete(cap_id) }

  # A change back of a retirement's cap. Where the return the cap marked had
  # cleared the unit's end, and the end goes back to where it stood then, the
  # mark goes, and a withdrawn return hands the end back to the leaving. Every
  # other return's end has changed since it was cleared. A return cleared the
  # end of the unit's latest period, so the lift of an earlier one takes its
  # mark away without checking that end, which the earlier cap never moved.
  # A return the cap never marked, recorded after it, is left as it was
  # where the lift leaves its end as it stood when cleared.
  def lift_capped(unit_id, cap_id, lifted_on, lifted)
    earlier = lifted && lifted[:entered_by] != @periods.fetch(unit_id, []).last&.fetch(:entered_by, nil)
    [ *@returns.zip(@return_ends), *@withdrawn ].each do |pair, cleared, restored|
      held = cleared[:ends][unit_id]
      as_cleared = earlier || (held && lifted_on == cleared_end_on(pair, held))
      next if as_cleared && !cleared[:capped]&.key?(cap_id)

      next cleared[:touched] << unit_id unless as_cleared

      next unless cleared[:capped]&.delete(cap_id) && held && restored && marked_units(cleared).exclude?(unit_id)

      @leaving_ends[unit_id] = held
      @held_ends |= [ unit_id ]
      restored << unit_id
    end
  end

  def cleared_end_on(pair, held) = held[:cleared_on] || [ pair.last.to_s, held[:last_change] ].max

  def return_ends_held = [ *@return_ends, *@withdrawn.map { it[1] } ]

  def marked_units(cleared) = cleared[:touched] | (cleared[:capped] || {}).values

  # The leaving a withdrawn return followed binds a correction only while
  # one of the ends it made couldn't be restored, as that end won't move,
  # and never once a leaving has stood before it. A return that cancelled its
  # leaving binds nothing.
  def withdrawn_floor
    @withdrawn.filter_map do |pair, cleared, _|
      pair.last&.to_date if !cleared[:passed] && !before_its_leaving?(pair) && marked_units(cleared).intersect?(cleared[:ends].keys)
    end.max
  end

  def pair(facts, *keys)
    missing = keys - facts.keys
    raise ArgumentError, "#{keys.join(" and ")} travel together; missing #{missing.join(", ")}" if missing.any?

    facts.slice(*keys)
  end

  def ensure_recorded!
    raise "Person not recorded" unless recorded?
    raise "This person has been forgotten" if forgotten?
  end

  # A sync can hold a leaving below a marking's floors, so a call repeating
  # it must reach {#move_status}'s no-op rather than be refused.
  def repeats_leaving?(data)
    left? && @last_status_change == [ OrgGraph::Events::PersonLeft, data.values_at(:effective_on, :provider) ]
  end

  # Already in the target status, the call writes nothing, unless it repeats the
  # last status event with a different date or provider: a corrected date or a
  # handover, written as a new event rather than lost.
  def move_status(event_class, to:, from:, provider:, effective_on:, after_start: true, extra: {}, **marker)
    ensure_recorded!
    data = provenance(provider, effective_on)

    if @employment_status == to
      return unless @last_status_change&.first == event_class
      return if @last_status_change.last == data.values_at(:effective_on, :provider)
    elsif !from.include?(@employment_status)
      raise "Can't move from #{@employment_status} to #{to}"
    end
    ensure_leaves_after_start!(data[:effective_on]) if to == "left" && after_start

    apply(event_class.new(data: data.merge(marked(**marker), extra)))
  end

  # Unfloored: a sync moves its leaving no earlier than the return
  # ({#before_return?}), and {#mark_leaving} floors its own.
  def correct_leaving_date(left_on, provider, upcoming_since: nil, **marker)
    data = provenance(provider, left_on)
    return if data[:effective_on] == @left_on

    ensure_leaves_after_start!(data[:effective_on])
    apply(OrgGraph::Events::PersonLeft.new(data: data.merge(marked(**marker), { upcoming_since: }.compact)))
  end

  # A rehire's row may still carry the old termination, which has come, or
  # name the new contract's end, which falls on or after its start. Only a
  # later date before that start can end the employment the leaving closed.
  def settles_from?(employment_status, left_on, started_on, today)
    return true if employment_status == "left"

    start = normalize_date(started_on, :started_on)
    left_on > today && start.present? && left_on < start
  end

  # A leaver's date on or before the sync's day corrects the leaving. A later
  # one waits for its day, in place of any other upcoming date. Whatever
  # else the provider sends settles an upcoming date: a correction's `PersonLeft`
  # clears it, and a date the stream already holds, or one a floor ignores,
  # drops it. A sync that sends no date leaves the upcoming date standing.
  def settle_leaving_date(left_on, provider:, today:, records_upcoming: true, connection: nil)
    floored = earlier_before_first_start?(left_on) || before_start?(left_on) || before_return?(left_on)
    if left_on > today && !floored
      return unless records_upcoming
      return if holds_upcoming_leaving?(left_on, provider, connection)
      return drop_upcoming_leaving(today, "superseded") if left_on == @left_on

      data = provenance(provider, today).merge(left_on:, connection_digest: connection&.digest, upcoming_since: restamped_since(left_on, provider, connection)).compact
      return apply(OrgGraph::Events::UpcomingLeavingDateRecorded.new(data:))
    end

    correct_leaving_date(left_on, provider) unless floored || left_on > today
    drop_upcoming_leaving(today, "superseded")
  end

  def holds_upcoming_leaving?(left_on, provider, connection)
    sent_by = @upcoming_leaving&.dig(:connection_digest)
    same_upcoming_leaving?(left_on, provider) && sent_by == connection&.digest
  end

  # A date recorded with no digest, or with the digest releases before
  # {Tenant::HrisConnection} stored, sent again under the account, is
  # stamped with its digest now and keeps the day it first arrived.
  def restamped_since(left_on, provider, connection)
    sent_by = @upcoming_leaving&.dig(:connection_digest)
    @upcoming_leaving[:upcoming_since] if same_upcoming_leaving?(left_on, provider) && (sent_by.nil? || connection&.legacy_digests&.include?(sent_by))
  end

  def same_upcoming_leaving?(left_on, provider) = @upcoming_leaving&.values_at(:left_on, :provider) == [ left_on, provider ]

  def refuse_upcoming_leaving(today)
    drop_upcoming_leaving(today, "refused")
    :refused
  end

  def drop_upcoming_leaving(effective_on, reason)
    return unless @upcoming_leaving

    apply(OrgGraph::Events::UpcomingLeavingDateDropped.new(
      data: provenance(@upcoming_leaving[:provider], effective_on).merge(left_on: @upcoming_leaving[:left_on], reason:)
    ))
  end

  def marked(marked_by_id: nil, marked_by_user_id: nil, acting_account_id: nil, as_platform_admin: nil)
    { marked_by_id:, marked_by_user_id:, acting_account_id:, as_platform_admin: }.compact
  end

  def write_return(replacing, provider:, effective_on:, **marker)
    replaced = @return_id
    extra = replacing ? { replaces_return: replaced } : {}
    move_status(OrgGraph::Events::PersonReturned, to: "employed", from: %w[left], provider:, effective_on:, extra:, **marker)
    settle_start(provider) if replacing && @return_id != replaced
  end

  # Writes the return and its settle on a copy, so the refusal reads the
  # employment History would fold from them, not a rule of its own. A fact
  # recorded under the return it replaces can't fall out of employment.
  def refuse_stranding_facts!(**return_args)
    trial = Marshal.load(Marshal.dump(self)).tap { it.version = version }
    trial.send(:write_return, true, **return_args)
    on, fact = stranded_fact(OrgGraph::Projections::History.employment_status(trial.status_events))
    return unless fact

    latest = ", so the latest return date is #{on}" if leaving_followed.nil? || on.to_date > leaving_followed
    raise "Can't move the return to #{normalize_date(return_args[:effective_on], :effective_on)}: #{fact} on #{on} was recorded under the return it replaces#{latest}"
  end

  # History drops a start date recorded under a replaced return, or while the
  # person was away, so the start is written again unless History already
  # reads it. It keeps the provider that set it.
  def settle_start(provider)
    started_on, start_provider = settled_start
    return if started_on.nil? || (started_on.to_s == @started_on.to_s && started_on.to_s == history_start)

    apply(OrgGraph::Events::StartDateChanged.new(data: provenance(start_provider || provider, started_on).merge(
      started_on:, settles_return: @return_id
    )))
  end

  def employed_on?(points, on) = points.select { |from, _| from.nil? || from <= on.to_date }.last&.last == "employed"

  # Each start is sorted against the leaving the return follows, as the stream
  # now holds it. A return that cancels the leaving goes back to the latest
  # start dated by it, or to the one History reads if none was. Otherwise the
  # spell starts on the latest start recorded since the leaving, when that is
  # dated after it. With none, the start held stays if History shows it, and the
  # spell starts on its return if not. None starts after the return, nor
  # before an absence History still reads, since History would not move it.
  def settled_start
    start = cancels_leaving? ? first_spell_start : spell_start
    start = [ @returns.last.first, nil ] if start && start.first > @returns.last.first
    return start if start && in_spell?(start.first)
    return history_start_point if cancels_leaving? && @started_on
    return if @started_on.nil? || history_shows?(@started_on.to_s)

    [ @returns.last.first, nil ]
  end

  # A return that replaced another has been through the settle, whether or not it wrote a start.
  def settled_return?
    since_return? && @status_events.drop(@status_events.rindex { leaving_event?(it) }.to_i).grep(OrgGraph::Events::PersonReturned).many?
  end

  # Writes the start on a copy, as {#refuse_stranding_facts!} writes a return.
  def fact_stranded_by(start)
    trial = Marshal.load(Marshal.dump(self)).tap { it.version = version }
    trial.send(:apply, start)
    stranded_fact(OrgGraph::Projections::History.employment_status(trial.status_events))
  end

  def stranded_fact(after)
    before = OrgGraph::Projections::History.employment_status(@status_events)
    @facts_in_spell.select { |on, _| employed_on?(before, on) && !employed_on?(after, on) }.min_by(&:first)&.first(2)
  end

  # A provider's start writes nothing, since every sync sends it again. One
  # before a time away or after the return is held off even when it strands no
  # fact: History would move the settled start off the return.
  def refuse_start!(start, (on, fact))
    return unless start.data[:provider] == OrgGraph::StructureAggregate::ESPALIA

    started_on = start.data[:started_on]
    raise "Can't change the start date to #{started_on}: #{start_refusal_reason(started_on, on, fact)}"
  end

  def start_refusal_reason(started_on, on, fact)
    away = OrgGraph::Projections::History.employment_status(@status_events)
                                         .find { |from, status| status == "left" && from && from.iso8601 > started_on.to_s }&.first
    return "it comes before their time away from #{away}" if away
    return "it comes after their return on #{@returns.last.first}, so correct the return instead" if started_on.to_s > @returns.last.first

    "#{fact} on #{on} was recorded under the return"
  end

  def history_shows?(on)
    OrgGraph::Projections::History.employment_status(@status_events).any? { |from, status| status == "employed" && from&.iso8601 == on }
  end

  def in_spell?(on)
    OrgGraph::Projections::History.employment_status(@status_events).none? { |from, status| status == "left" && from && from.iso8601 > on }
  end

  def first_spell_start = recorded_starts.select { |on, _| on <= leaving_followed.iso8601 }.last

  # A leaving with no date has no first spell, so every start since it counts.
  # A provider's latest word wins: a start it sends again from before the
  # leaving means the spell has no start of its own.
  def spell_start
    latest = recorded_starts(@status_events.drop(absence_began.to_i + 1)).last
    latest if latest && (leaving_followed.nil? || latest.first > leaving_followed.iso8601)
  end

  # A leaving corrected while the person is away keeps the starts recorded since the first one.
  def absence_began
    latest = @status_events.rindex { leaving_event?(it) } or return
    returned = @status_events.first(latest).rindex { it.is_a?(OrgGraph::Events::PersonReturned) }
    (returned.to_i..latest).find { leaving_event?(@status_events[it]) }
  end

  def leaving_event?(event)
    event.is_a?(OrgGraph::Events::PersonLeft) ||
      (event.is_a?(OrgGraph::Events::PersonRecorded) && event.data[:employment_status] == "left")
  end

  # Every start the person's own events set, oldest first, as [date, provider]; a settle only copies one.
  def recorded_starts(events = @status_events)
    events.filter_map do |event|
      on = case event
      when OrgGraph::Events::PersonRecorded then event.data[:started_on]
      when OrgGraph::Events::PersonJoined then event.data[:effective_on]
      when OrgGraph::Events::StartDateChanged then event.data[:started_on] unless event.data[:settles_return]
      end
      [ on.to_s, event.data[:provider] ] if on
    end
  end

  def history_start = history_start_point&.first

  def shown_spell_start(status_events)
    OrgGraph::Projections::History.employment_status(status_events).reverse
                                  .drop_while { |_, status| status != "employed" }
                                  .take_while { |_, status| status == "employed" }.last&.first
  end

  # As [date, provider], the provider being the one History records on the start.
  def history_start_point
    points = OrgGraph::Projections::History.employment_status_with_provider(@status_events)
    points.reverse.take_while { |_, status| status == "employed" }.last&.then { |from, _, provider| [ from&.iso8601, provider ] }
  end


  def cancels_leaving? = leaving_followed && returned_on <= leaving_followed + 1


  # The returns as History dates their absences. A sync's return dated before
  # the leaving it follows, a leaving yet to take effect, holds from its date
  # on: an absence it falls in ends on it, even one a return it cleared from
  # the withdrawn ones ended, and the returns after it give way.
  # In none, it cancels its leaving, so the floors fall back to the return
  # before it. The stream keeps every return, as History's standing does.
  def standing_returns
    @returns.zip(@return_ends).each_with_object([]) do |((on, left), cleared), standing|
      next standing << [ on, left ] unless before_its_leaving?([ on, left ])

      standing.reject! { |back, _| back.to_date > on.to_date }
      away = [ *@returns, *cleared&.dig(:withdrawn), *@withdrawn.map(&:first) ].find { |back, from| from && back.to_date > on.to_date && from.to_date + 1 < on.to_date && back.to_date > from.to_date }
      standing << [ on, away.last ] if away
    end
  end

  def before_its_leaving?((on, left)) = left.present? && on.to_date < left.to_date

  def standing_return = standing_returns.last

  def standing_returned_on = standing_return&.first&.then { it.to_date }

  def return_date(started_on)
    started_on = normalize_date(started_on, :started_on)
    started_on if started_on && @left_on && started_on > @left_on
  end

  # A sync's leaving, never dated after the sync. A leaving date the floors
  # rule out leaves on the sync's date, even before a start still ahead: a
  # stream written before starts were held to the sync's date can hold one,
  # and the leaving must still end their access. The start floor is judged
  # as if they had already left on the sync's date, as the repeat sync of the
  # same row judges it in {#settle_leaving_date}.
  def leave_on_sync(left_on, provider:, today:)
    start = @started_on if @employment_status == "employed"
    floored = before_first_start?(left_on) || before_start?(left_on, as_left_on: today, left_from: @employment_status) ||
              before_return?(left_on)
    effective_on = floored ? today : [ left_on, today ].min
    move_status(OrgGraph::Events::PersonLeft, to: "left", from: %w[pending employed], provider:, effective_on:,
                                              after_start: !(start && start > effective_on))
  end

  # A sync's date before every start the stream has recorded can't be a
  # leaving, whatever floor the stream's state leaves; a marking keeps its own.
  def before_first_start?(left_on)
    first = recorded_starts.map { Date.iso8601(it.first) }.min
    first.present? && normalize_date(left_on, :left_on).to_date < first
  end

  # Such a date may still move a leaving later, never earlier.
  def earlier_before_first_start?(left_on) = before_first_start?(left_on) && !(left? && left_on.to_date > self.left_on)

  def before_start?(left_on, **as_left)
    left_on = normalize_date(left_on, :left_on).to_date
    floor = start_floor(**as_left)
    floor.present? && !withdraws_return?(left_on) && left_on < floor
  end

  # A leaving before the latest standing return replaces it, so the start of
  # the spell that return opened doesn't bind it (#1178).
  def withdraws_return?(left_on) = standing_returned_on.present? && left_on < standing_returned_on

  # A hire who never started may drop out at any date, before or after a correction.
  def ensure_leaves_after_start!(left_on)
    raise "A person can't leave before they start" if before_start?(left_on)
  end

  # A return dated before the leaving it followed cancelled that leaving, and
  # no leaving before it may withdraw it (#1169), even once they have left
  # again, so the return is the earliest leaving date.
  def cancelled_leaving_floor
    return unless @returns.last && before_its_leaving?(@returns.last)

    [ returned_on, "Their return on #{returned_on.iso8601} cancelled the leaving recorded for #{leaving_followed.iso8601}, " \
                   "so the earliest leaving date is #{returned_on.iso8601}" ]
  end

  # The start, a withdrawn return's leaving, the latest return and the
  # caller's own floors, each a date and the refusal naming it. A leaving the
  # day before a return replaces it, unless the leaving that return followed is later.
  def leaving_floors(left_on = nil, floors = [])
    back, followed = standing_returned_on, return_followed
    return_floor = if back && followed && followed >= back - 1
      [ followed, "They left on #{followed.iso8601} before returning on #{back.iso8601}, the earliest leaving date" ]
    elsif back
      [ back - 1, "They returned on #{back.iso8601}, so the earliest leaving date is #{(back - 1).iso8601}" ]
    end
    others = [ withdrawn_floor && [ withdrawn_floor, "They left on #{withdrawn_floor.iso8601} before the return this leaving replaced, the earliest leaving date" ],
               return_floor, cancelled_leaving_floor, *floors ].compact
    [ start_leaving_floor(left_on, others), restore_leaving_floor(left_on, others), *others ].compact
  end

  # A leaving on or after a withdrawn return brings it back (#1196), so it
  # closes that time back again and can't fall before the start History
  # showed for it. A date before the return leaves it withdrawn.
  def restore_floor(left_on)
    return unless left_on && !withdraws_return?(left_on)

    pair, cleared, = @withdrawn.select { |withdrawn, _| withdrawn.first.to_date <= left_on }.max_by { it.first.first.to_date }
    start = cleared&.dig(:time_back_start)
    [ pair.first.to_date, start ] if start && start > pair.first.to_date
  end

  def restore_leaving_floor(left_on, others)
    floor = restore_floor(left_on) or return
    returned, start = floor

    [ start, spell_start_refusal(others.map(&:first).max, returned:, start:, leaving_before: "leaves the return withdrawn") ]
  end

  # While a return stands, a leaving on or after it closes the spell it
  # opened, so it can't fall before that spell's start. A date before the
  # return still may, as it withdraws the return.
  def start_leaving_floor(left_on, others)
    return unless start_floor
    returned = standing_returned_on
    return [ start_floor, "They started on #{start_floor.iso8601}, the earliest leaving date" ] unless returned
    return if left_on && withdraws_return?(left_on)

    [ start_floor, spell_start_refusal(others.map(&:first).max, returned:, start: start_floor, leaving_before: "withdraws the return") ]
  end

  # A standing return's own floor is the day before it or later, so only that day can withdraw it.
  def spell_start_refusal(earliest, returned:, start:, leaving_before:)
    refusal = "They returned on #{returned.iso8601} and their time back starts on #{start.iso8601}, so a leaving can't fall between those dates"
    return "#{refusal}, and the earliest leaving date is #{start.iso8601}" if earliest && earliest >= returned

    "#{refusal}. A leaving on #{(returned - 1).iso8601} #{leaving_before} instead"
  end

  # A value the person already holds, from the same provider, writes nothing.
  # The effective date is not compared: a sync dates every comparison today.
  def change(event_class, provider, effective_on, **facts)
    ensure_recorded!
    data = provenance(provider, effective_on)
    return if facts.all? { |key, value| fact_point(key, data[:effective_on])&.then { [ it.value, it.provider ] } == [ value, provider ] }

    apply(event_class.new(data: data.merge(facts)))
  end

  FactPoint = Data.define(:on, :value, :provider, :supplied)
  private_constant :FactPoint

  # Each fact keeps its dated values, so a backdated one fills in the days
  # before a later one without replacing it, and a later one on the same date
  # replaces the earlier.
  #
  # A recording holds every fact, so a blank one there means only that none
  # was given; a blank in a change means the provider cleared it.
  def hold_facts(data, keys, recording: false)
    keys.each do |key|
      points = (@fact_points[key] ||= [])
      points.reject! { it.on == data[:effective_on] }
      points << FactPoint.new(on: data[:effective_on], value: data[key], provider: data[:provider],
                              supplied: !recording || !data[key].nil?)
      points.sort_by!(&:on)
    end
  end

  def fact_point(key, on) = @fact_points[key]&.reverse_each&.find { it.on <= on }

  def provenance(provider, effective_on)
    raise "Unknown provider: #{provider}" unless PROVIDERS.include?(provider)

    effective = normalize_date(effective_on, :effective_on)
    raise "Effective date can't be blank" if effective.nil?

    { person_id: @person_id, provider: provider, effective_on: effective }
  end

  def normalize_date(value, name)
    return nil if value.blank?

    (value.is_a?(String) ? Date.iso8601(value) : value.to_date).iso8601
  rescue Date::Error, NoMethodError
    raise "Invalid #{name}: #{value}"
  end

  def label(value)
    value.to_s.strip.presence
  end

  def validated_manager(manager_id)
    manager_id = manager_id.presence
    raise "A person can't manage themselves" if manager_id && manager_id == @person_id

    manager_id
  end

  def validated_fte(fte)
    validated_fraction(fte, "FTE")
  end

  def validated_fraction(value, name)
    return nil if value.blank?

    fraction = Float(value)
    raise "#{name} must be greater than 0 and at most 1: #{value}" unless fraction.positive? && fraction <= 1

    fraction
  rescue ArgumentError, TypeError
    raise "Invalid #{name}: #{value}"
  end

  def validated_unit(unit_id)
    raise "Unit id must be a UUID: #{unit_id}" unless OrgGraph::StructureAggregate::UUID.match?(unit_id.to_s)

    unit_id.to_s.downcase
  end

  # ── Event handlers ──

  on OrgGraph::Events::PersonRecorded do |event|
    @person_id = event.data[:person_id]
    @employment_status = event.data[:employment_status]
    @status_events << event
    note_start(event.data[:started_on])
    @left_on = event.data[:left_on]
    @left_from = "pending" if @employment_status == "left" && @left_on && @started_on && @left_on.to_date < @started_on.to_date
    @fact_points = {}
    hold_facts(event.data, FACT_KEYS, recording: true)
    recorded = FACT_KEYS.find { !event.data[it].nil? }
    @facts_in_spell = recorded ? [ [ event.data[:effective_on], RECORDED_FACT_NOUNS.fetch(recorded), event.event_id, nil ] ] : []
  end

  {
    OrgGraph::Events::PersonJoined => "employed",
    OrgGraph::Events::PersonLeft => "left",
    OrgGraph::Events::PersonReturned => "employed"
  }.each do |event_class, status|
    on event_class do |event|
      @status_events << event
      @held_ends = []
      @ends_to_return = {}
      replaces_return = event_class == OrgGraph::Events::PersonReturned && @last_status_change&.first == event_class
      @left_from = @employment_status if event_class == OrgGraph::Events::PersonLeft && @employment_status != "left"
      @left_on_before = (@left_on if @employment_status == "left") if event_class == OrgGraph::Events::PersonLeft
      @employment_status = status
      @last_status_change = [ event_class, event.data.values_at(:effective_on, :provider) ]
      note_start(event.data[:effective_on]) if event_class == OrgGraph::Events::PersonJoined
      if event_class == OrgGraph::Events::PersonLeft
        @left_on = event.data[:effective_on]
        @leaving_ids << event.event_id
        @withdrawn.each { |pair, cleared, _| cleared[:passed] = true if pair.last && @left_on.to_date < pair.last.to_date }
        withdraw_or_restore_returns
        note_correction
      end
      if event_class == OrgGraph::Events::PersonReturned
        @returns.pop if replaces_return
        cleared = replaces_return ? @return_ends.pop : { ends: ends_as_they_stand, touched: Set.new, since: @status_events.size - 1 }
        # After a withdrawn return this follows the withdrawing leaving, later than History's, so refusals are only stricter.
        @returns << [ event.data[:effective_on], @left_on ]
        cleared[:at] = @status_events.size - 1
        @return_ends << cleared
        @hidden_spans.concat(@withdrawn.map { it[1][:span] })
        (cleared[:withdrawn] ||= []).concat(@withdrawn.map(&:first))
        @withdrawn.clear
        @withdrawn_from = nil
        @return_id = event.event_id
        @facts_in_spell = [] unless replaces_return
      end
      carry_cancelled_ends(event_class)
      # PersonJoined moves only a pending hire, and only a leaver has an upcoming date.
      @upcoming_leaving = nil unless event_class == OrgGraph::Events::PersonJoined
    end
  end

  # A return dated before the leaving it followed cancelled it, so the next
  # leaving moves the ends that leaving made, unless something moves them first.
  def carry_cancelled_ends(event_class)
    @carried_ends.clear if event_class == OrgGraph::Events::PersonLeft
    return unless event_class == OrgGraph::Events::PersonReturned

    @leaving_ends.clear unless before_its_leaving?(@returns.last)
    @carried_ends = @leaving_ends.keys.to_set
  end

  on OrgGraph::Events::UpcomingLeavingDateRecorded do |event|
    @upcoming_leaving = event.data.slice(:left_on, :provider, :connection_digest)
                                  .merge(upcoming_since: event.data[:upcoming_since] || event.data[:effective_on])
  end

  on OrgGraph::Events::UpcomingLeavingDateDropped do |_event|
    @upcoming_leaving = nil
  end

  # A leaving dated before a return, or the day before it, withdraws that
  # return, and hides the starts recorded in its time back: those recorded
  # since the absence it ended began, which the return took, and before the
  # leaving that closed it. The start
  # History showed for that time back stays with the withdrawn return, as
  # the floor of a leaving that would bring it back. A later leaving dated
  # on or after a withdrawn return brings it back, with its starts, the last
  # withdrawn first. A return since leaves it withdrawn. A
  # leaving dated before the one a withdrawn return followed corrects when
  # that absence began, so the return comes back following the latest one.
  def withdraw_or_restore_returns
    left_on = @left_on.to_date
    going = @returns.each_index.select { @returns[it].first.to_date > left_on }
    if going.any?
      closed_by = @status_events.size - 1
      going.sort_by { [ @returns[it].first.to_date, it ] }.reverse_each do
        cleared = @return_ends[it]
        cleared.merge!(time_back_start: shown_spell_start(@status_events.first(closed_by)), span: time_back_span(cleared[:since]))
        closed_by = cleared[:since]
        withdraw_return(@returns[it], cleared)
      end
      @returns, @return_ends = [ @returns, @return_ends ].map { |list| list.reject.with_index { |_, at| going.include?(at) } }
    else
      restore_return(*@withdrawn.pop) while @withdrawn.last && @withdrawn.last.first.first.to_date <= left_on
    end
    @withdrawn_from = @withdrawn.last&.first&.last
    show_latest_start
  end

  # The status-event positions after the leaving that began the absence a
  # return ended, and before the leaving that closed its time back.
  def time_back_span(since)
    returned = @status_events.first(since).rindex { it.is_a?(OrgGraph::Events::PersonReturned) }
    began = (returned.to_i...since).find { leaving_event?(@status_events[it]) }
    closed = (since + 1...@status_events.size).find { @status_events[it].is_a?(OrgGraph::Events::PersonLeft) }
    (began ? began + 1 : since + 1)...closed
  end

  def note_start(started_on)
    @starts << [ started_on, @status_events.size - 1 ]
    show_latest_start
  end

  # The latest start recorded outside a withdrawn time back.
  def show_latest_start
    hidden = [ *@hidden_spans, *@withdrawn.map { it[1][:span] } ]
    @started_on = @starts.reverse.find { |_, at| hidden.none? { it.cover?(at) } }&.first
  end

  # The absence a leaving dates ends at the earliest return it withdrew.
  def note_correction
    pair, cleared, = @withdrawn.last
    return unless pair&.last

    cleared[:corrected_on] = (@left_on if @left_on.to_date < pair.last.to_date)
  end

  # The membership ends the return cleared are the leaving's again, unless
  # a unit has changed since. Those this leaving restores stay where they
  # are: History still dates the absence from the leaving the return followed.
  # A return before its leaving cancelled it, so this leaving moves them.
  def withdraw_return(pair, cleared)
    restored = cleared[:ends].except(*marked_units(cleared))
    @leaving_ends.merge!(restored)
    @held_ends |= restored.keys unless before_its_leaving?(pair)
    cleared.delete(:passed)
    @withdrawn << [ pair, cleared, restored.keys ]
  end

  # The leaving's ends with the day each stood at when a return cleared them,
  # or the day a retirement held it back from, so the retirement caps it again.
  def ends_as_they_stand
    @leaving_ends.to_h do |unit_id, held|
      [ unit_id, held.merge(cleared_on: cap_pair(unit_id)[:uncapped_on]&.to_s || @membership_ends[unit_id]) ]
    end
  end

  # The return clears its leaving's ends again, and they go back to where they
  # stood when it cleared them, unless a correction since dated the absence
  # earlier: then they stay where the correction put them. An end a
  # retirement caps since still takes that way back, for a change back to use.
  def restore_return(pair, cleared, restored)
    corrected_on = cleared.delete(:corrected_on)
    @returns << (corrected_on ? [ pair.first, corrected_on ] : pair)
    @return_ends << cleared
    taken_back = carried_since(cleared, restored)
    taken_back.each { @leaving_ends.delete(it) }
    taken_back.each { cleared[:ends][it] = cleared[:ends][it].merge(cleared_on: @membership_ends[it]) } if corrected_on
    restored.each do |unit_id|
      held = @leaving_ends.delete(unit_id)
      next unless held && (marked_units(cleared).exclude?(unit_id) || cap_pair(unit_id)[:capped_by_id])
      next cleared[:ends][unit_id] = held.merge(cleared_on: cap_pair(unit_id)[:uncapped_on]&.to_s || @membership_ends[unit_id]) if corrected_on

      on = cleared.dig(:ends, unit_id, :cleared_on) || [ pair.last.to_s, held[:last_change] ].max
      @ends_to_return[unit_id] = { on:, provider: held[:provider] }
    end
  end

  # The ends a cancelled leaving made that a leaving took over since, which
  # are the absence's again once the return stands after that leaving.
  def carried_since(cleared, restored)
    cleared[:ends].filter_map do |unit_id, held|
      unit_id if restored.exclude?(unit_id) && @leaving_ends.dig(unit_id, :caused_by) == held[:caused_by]
    end
  end

  FACT_CHANGES.each do |event_class|
    on event_class do |event|
      hold_facts(event.data, event.data.keys & FACT_KEYS)
      note_fact_in_spell(event)
    end
  end

  on OrgGraph::Events::PersonForgotten do |_event|
    @forgotten = true
    @upcoming_leaving = nil
  end

  on OrgGraph::Events::StartDateChanged do |event|
    @status_events << event
    note_start(event.data[:started_on])
  end

  OrgGraph::MembershipFold::EVENTS.each do |type|
    on(type) do |event|
      held = @memberships[event.data[:unit_id]]
      moved = moved_period(event)
      @membership_fold.apply(event)
      note_fact_in_spell(event)
      note_cap(event, moved)
      note_leaving_end(event, held, moved)
    end
  end

  # The facts recorded under the start or return a correction could move,
  # with those a recording carries noted when it is applied.
  # Only what someone recorded counts, as History keeps it: a move of an end
  # is the system's and carries the end it moved to its new day, and a change
  # back on the same day withdraws the change.
  def note_fact_in_spell(event)
    return unless since_return? || start_correctable?
    return follow_moved_end(event) if event.is_a?(OrgGraph::Events::MembershipEndMoved)

    on = event.data[:effective_on]
    withdrawn = @facts_in_spell.index { |day, _, id| id == event.data[:changed_back_id] && day == on }
    return @facts_in_spell.delete_at(withdrawn) if withdrawn

    @facts_in_spell << [ on, FACT_NOUNS.fetch(event.class), event.event_id, event.data[:unit_id] ]
  end

  def follow_moved_end(event)
    moved = @facts_in_spell.find do |day, noun, _, unit_id|
      noun == FACT_NOUNS[OrgGraph::Events::MembershipEnded] && unit_id == event.data[:unit_id] && day.to_s == event.data[:was_on].to_s
    end
    moved[0] = event.data[:effective_on] if moved
  end

  # The ends a leaving made: what end_memberships writes while the person has
  # left, with no actor and no change-back, on the leaving date or the
  # membership's last change if later. Any other change to that unit, or a
  # return, drops it, as the end is no longer the leaving's alone.
  def note_leaving_end(event, held, moved)
    units = event.data.values_at(:unit_id, :from_unit_id).compact
    if event.is_a?(OrgGraph::Events::MembershipEndMoved)
      @ends_to_return.delete(event.data[:unit_id])
      @leaving_ends.delete(event.data[:unit_id]) if @carried_ends.delete?(event.data[:unit_id])
      # A retirement's cap, or its change back, isn't the leaving's to undo. A
      # leaving's own move a retirement holds back carries a cap too, but
      # never moves the end earlier, as a cap does. A change back that hands
      # the end back to the leaving holding it leaves it the leaving's, and
      # takes away the mark that retirement's cap made; see {#lift_capped}.
      retirement_cap = event.data[:capped_by_id] && event.data[:effective_on].to_s < event.data[:was_on].to_s
      @leaving_cap_ids << event.event_id if event.data[:capped_by_id] && !retirement_cap
      changed_back = event.data[:changed_back_id]
      if retirement_cap
        mark_capped(event.data[:unit_id], event.event_id)
      elsif @leaving_cap_ids.include?(changed_back) || @leaving_ends.key?(event.data[:unit_id])
        unmark_capped(changed_back)
      elsif changed_back
        lift_capped(event.data[:unit_id], changed_back, event.data[:effective_on].to_s, moved)
      end
      return
    end

    units.each { @leaving_ends.delete(it) }
    touch_return_ends(units)
    return unless leaving_end?(event, held)

    @leaving_ends[event.data[:unit_id]] = { last_change: held[:changed_on].to_s, provider: event.data[:provider],
                                            caused_by: event.metadata[:causation_id] }
  end

  # The ends a retirement holds back, one per membership of the unit, which
  # the retirement's change back may lift. Any other move of that end drops
  # its cap; a later membership of the unit leaves it, and bounds its lift.
  def note_cap(event, moved)
    return unless event.is_a?(OrgGraph::Events::MembershipEndMoved)

    data = event.data
    moved ||= @periods.fetch(data[:unit_id], []).find { it[:last] == data[:effective_on].to_s }
    period = moved && period_key(moved)
    return unless period

    caps = (@caps[data[:unit_id]] ||= {})
    caps.delete(period)
    return unless data[:capped_by_id]

    caps[period] = { capped_by_id: data[:capped_by_id], uncapped_on: data[:uncapped_on].to_s,
                    on: data[:effective_on].to_s, provider: data[:provider], cap_id: event.event_id }
    ((@capped[data[:unit_id]] ||= {})[period] ||= {})[data[:capped_by_id]] = event.event_id
  end

  # The period an end move names, found before the fold moves its last day
  # onto one another period may already end on.
  def moved_period(event) = @membership_fold.named_period(event)

  def leaving_end?(event, held)
    data = event.data
    on = data[:effective_on].to_s
    event.is_a?(OrgGraph::Events::MembershipEnded) && @employment_status == "left" && held &&
      data.values_at(:ended_by_id, :changed_back_id).none? && @membership_ends[data[:unit_id]] == on &&
      on == [ @left_on.to_s, held[:changed_on].to_s ].max
  end
end
