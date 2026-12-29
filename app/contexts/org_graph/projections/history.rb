# frozen_string_literal: true

# Synchronous projection of every fact's history with two times: when it took
# effect, and when the Org Graph learned it. Answers "what was true on date X"
# and "what did we know at instant Y" for person facts, memberships,
# structure and ownership.
#
# Writes `org_fact_periods`, and nothing else writes it. Each event revises
# the timelines it touches: the periods it changes are superseded at the
# event's timestamp and their replacements added, so a backdated fact splits
# the periods only for knowledge from then on.
#
# Dates follow the events. A membership's or a unit's end date is its last
# day, and so is a leaving date and an owner's removal, so the period after
# it begins the next day. A move leaves one unit and joins the other on the
# same date. Employment begins on the start date when one is held. A
# change-back dated on the day of the change it reverses withdraws that
# change and the change backs traced to it, as though none took effect.
# `PersonForgotten` needs nothing here: the rows hold ids, and the history
# stays.
#
# Each kind of unit (a taxonomy level) has one timeline: its name, place in
# the list, provider and, once stated, its rules, which {OrgGraph::Taxonomy}
# reads. A taxonomy's dates may run backwards in older streams, so a kind's
# change never starts before its last one: the order of events decides.
#
class OrgGraph::Projections::History
  # Stable identifier used as the natural key in `projection_versions.name`.
  PROJECTION_NAME = "org_graph/history"

  # Bump when `reset!` or any handler would write different state from the
  # same event payload than before. Version 6 shows a membership that begins
  # on the day the one before it ended for its whole length, and names the
  # period an end move moves by the cap it changes back. Version 7 folds a
  # return a leaving withdrew as the person aggregate holds it: gone while
  # withdrawn, back once a later leaving moves to on or after it. Version 9
  # folds an owner or membership again when a change back withdraws the
  # withdrawal before it. Version 10 moves the period a withdrawal of a
  # withdrawal brought back when an end move names that withdrawal. Version
  # 11 learns a settled start at the moment of the return it settles.
  CODE_VERSION = 11

  # The events a person's employment status folds from.
  STATUS_EVENTS = [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonJoined, OrgGraph::Events::PersonLeft,
                    OrgGraph::Events::PersonReturned, OrgGraph::Events::StartDateChanged ].freeze
  # The status events that change the status, which {OrgGraph::PersonAggregate} also counts from.
  STATUS_CHANGES = [ OrgGraph::Events::PersonJoined, OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ].freeze
  private_constant :STATUS_CHANGES

  PERSON = "person"
  UNIT = "unit"
  SUCCESSION = "succession"
  LEVEL = "level"

  # The person fact each change event writes, with the fields it holds.
  PERSON_FACTS = {
    OrgGraph::Events::TitleChanged => [ "title", %i[title] ],
    OrgGraph::Events::LevelChanged => [ "level", %i[level] ],
    OrgGraph::Events::ManagerChanged => [ "manager", %i[manager_id] ],
    OrgGraph::Events::CostCentreChanged => [ "cost_centre", %i[cost_centre] ],
    OrgGraph::Events::SiteChanged => [ "site", %i[site country] ],
    OrgGraph::Events::EmploymentChanged => [ "employment", %i[fte employment_type] ]
  }.freeze

  # A point with no date holds from before every dated one.
  Point = Struct.new(:from, :value, :provider, :event_id) do
    def on = from || Date.jd(0)
  end
  private_constant :Point

  # @return [Array<Class>]
  def self.handled_events
    PERSON_FACTS.keys + [
      OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonJoined, OrgGraph::Events::PersonLeft,
      OrgGraph::Events::PersonReturned, OrgGraph::Events::StartDateChanged,
      OrgGraph::Events::MembershipSet, OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipMoved,
      OrgGraph::Events::MembershipEndMoved, OrgGraph::Events::UnitCreated, OrgGraph::Events::UnitRenamed, OrgGraph::Events::UnitMoved,
      OrgGraph::Events::UnitKindChanged, OrgGraph::Events::UnitRetired, OrgGraph::Events::UnitReinstated,
      OrgGraph::Events::UnitSucceeded,
      OrgGraph::Events::UnitOwnerAdded, OrgGraph::Events::UnitOwnerRemoved,
      OrgGraph::Events::TaxonomyDefined, OrgGraph::Events::LevelProviderSet
    ]
  end

  # Truncates every read model this projection writes, scoped to one tenant.
  #
  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) { OrgFactPeriod.where(tenant_id: tenant.id).delete_all }
  end

  # A person's employment status as this projection would fold their events,
  # held in memory: nothing is read from or written to `org_fact_periods`.
  # The person aggregate decides when to settle a start date from it.
  #
  # @param events [Array<RubyEventStore::Event>] the person's status events, oldest first
  # @return [Array<Array((Date, nil), (String, nil))>] [first day, employment_status] pairs in date order
  def self.employment_status(events) = new.employment_status(events)

  # As {.employment_status}, with the provider History records on each point.
  #
  # @param events [Array<RubyEventStore::Event>] the person's status events, oldest first
  # @return [Array<Array((Date, nil), (String, nil), String)>] [first day, employment_status, provider] in date order
  def self.employment_status_with_provider(events) = new.employment_status_with_provider(events)

  # Each kind of unit's points as this projection would fold the structure's
  # events, held in memory: nothing is read from or written to
  # `org_fact_periods`. The structure aggregate checks against it, so a
  # refusal that must agree with History reads the days History gives.
  #
  # @param events [Array<RubyEventStore::Event>] the structure's TaxonomyDefined and LevelProviderSet events, oldest first
  # @return [Hash{String => Array<Array((Date, nil), (Hash, nil), String)>}] each kind's [first day, value, event id] in date order
  def self.kind_points(events) = new.kind_points(events)

  # The returns the person aggregate holds, and the leavings that date each
  # absence, so the rest are folded as though they were never written. A
  # return replaces a return before it. A leaving dated before a return, or
  # the day before it, withdraws it, until a later leaving dated on or after
  # it brings it back. While it stays withdrawn the absence runs from the
  # leaving before it, as every leaving that follows a withdrawn return is
  # gone, and so is one repeating the date that withdrew it, unless that date
  # is earlier still and corrects it. A return since ends that absence, as
  # those leavings stay gone. After a return, of leavings with no
  # return between them, the last dates the absence.
  #
  # @param events [Array<RubyEventStore::Event>] a person's status events, oldest first
  # @return [Array<RubyEventStore::Event>] the events without the returns and leavings that don't stand
  def self.standing(events)
    returns, withdrew, moved = standing_returns(events.select { STATUS_CHANGES.include?(it.class) || recorded_leaving?(it) })
    dropped = events.select { it.is_a?(OrgGraph::Events::PersonReturned) && returns.exclude?(it) }
    dropped += withdrew.flat_map { |gone, leavings| gone.none? { returns.include?(it) } ? leavings : [] }
    kept = events - dropped
    moved.each do |returned, leaving|
      next unless returns.include?(returned)

      kept.delete(leaving)
      kept.insert(kept.index(returned), leaving)
    end
    since_return = kept.select { STATUS_CHANGES.include?(it.class) }.drop_while { !it.is_a?(OrgGraph::Events::PersonReturned) }
    later_leavings = since_return.each_cons(2).filter_map do |earlier, later|
      earlier if earlier.is_a?(OrgGraph::Events::PersonLeft) && later.is_a?(OrgGraph::Events::PersonLeft)
    end
    kept - later_leavings
  end

  def self.standing_returns(changes)
    returns, withdrawn, withdrew, corrections, moved, left_on = [], [], [], {}, {}, nil
    followed_by = ->(returned) { moved[returned] || changes[0...changes.index(returned)].select { leaving?(it) }.last }
    changes.each_with_index do |event, at|
      case event
      when OrgGraph::Events::PersonReturned
        returns.pop if at.positive? && changes[at - 1].is_a?(OrgGraph::Events::PersonReturned)
        returns << event
        withdrawn.clear
      when OrgGraph::Events::PersonLeft
        on = status_date(event)
        going = returns.select { status_date(it) > on }.sort_by { [ status_date(it), changes.index(it) ] }
        if going.any?
          leavings = (going.map { changes.index(it) }.min..at).filter_map do |index|
            changes[index] if changes[index].is_a?(OrgGraph::Events::PersonLeft) && going.include?(return_before(changes, index, returns))
          end - moved.values
          followed = followed_by.(going.first)
          leavings.pop if followed && on < leaving_date(followed) && leavings.last == event
          withdrew << [ going, leavings ]
          withdrawn.concat(going.reverse)
          returns -= going
        elsif withdrawn.last && status_date(withdrawn.last) > on
          withdrew.last[1] << event if withdrew.any? && on == left_on && withdrew.last[1].last&.then { status_date(it) == on }
        else
          while withdrawn.last && status_date(withdrawn.last) <= on
            returned = withdrawn.pop
            moved[returned] = corrections.delete(returned) if corrections[returned]
            returns << returned
          end
        end
        if withdrawn.last
          followed = followed_by.(withdrawn.last)
          corrections[withdrawn.last] = (event if followed && on < leaving_date(followed))
        end
        left_on = on
      end
    end
    [ returns, withdrew, moved ]
  end
  private_class_method :standing_returns

  def self.status_date(event) = Date.iso8601(event.data[:effective_on].to_s)
  private_class_method :status_date

  # The return a leaving follows: the latest before it that still stands.
  def self.return_before(changes, index, standing) = (changes[0...index].grep(OrgGraph::Events::PersonReturned) & standing).last
  private_class_method :return_before

  # A return can follow the leaving the person was recorded with, dated by
  # its left_on rather than when it was recorded.
  def self.recorded_leaving?(event) = event.is_a?(OrgGraph::Events::PersonRecorded) && event.data[:left_on].present?
  private_class_method :recorded_leaving?

  def self.leaving?(event) = event.is_a?(OrgGraph::Events::PersonLeft) || recorded_leaving?(event)
  private_class_method :leaving?

  def self.leaving_date(event) = recorded_leaving?(event) ? Date.iso8601(event.data[:left_on].to_s) : status_date(event)
  private_class_method :leaving_date

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) do
      OrgFactPeriod.transaction { dup.learn_from(event) unless already_learned?(event) }
    end
  end

  # @see .employment_status
  def employment_status(events)
    status_points(events).map { |point| [ point.from, status_of(point) ] }
  end

  # @see .employment_status_with_provider
  def employment_status_with_provider(events)
    status_points(events).map { |point| [ point.from, status_of(point), point.provider ] }
  end

  # @see .kind_points
  def kind_points(events)
    kinds = {}
    known = events.index_by(&:event_id)
    events.each { |event| dup.fold_kind(event, kinds, known) }
    kinds.transform_values { |points| points.map { [ it.from, it.value, it.event_id ] } }
  end

  protected

  # Events not yet stored, such as those of a change still being written, are
  # read from `known`.
  def fold_kind(event, kinds, known)
    @kinds = kinds
    @known = known
    learn_from(event)
  end

  def status_points(events)
    timeline = []
    self.class.standing(events).each { |event| dup.fold_status(event, timeline) }
    timeline
  end

  def fold_status(event, timeline)
    @timeline = timeline
    learn_from(event)
  end

  # One subscriber instance serves every publishing thread, so each event is
  # learned on a copy that holds its state.
  def learn_from(event)
    @event = event
    @data = event.data
    @withdrawing = withdraws_original?
    return refold_facts if refolds?

    learn
  end

  def fold_refolded(event, refolded)
    @refolded = refolded
    learn_from(event)
  end

  private

  def learn
    case @event
    when *PERSON_FACTS.keys then person_fact(*PERSON_FACTS.fetch(@event.class))
    when OrgGraph::Events::PersonRecorded then person_recorded
    when OrgGraph::Events::PersonJoined then person_joined
    when OrgGraph::Events::PersonLeft then person_left
    when OrgGraph::Events::PersonReturned then person_returned
    when OrgGraph::Events::StartDateChanged then start_date_changed
    when OrgGraph::Events::MembershipSet then membership(@data[:unit_id], effective_on, terms, enters: -> { enters_unit? })
    when OrgGraph::Events::MembershipEnded then membership(@data[:unit_id], effective_on + 1, nil)
    when OrgGraph::Events::MembershipMoved then membership_moved
    when OrgGraph::Events::MembershipEndMoved then membership_end_moved
    when OrgGraph::Events::UnitCreated then unit_created
    when OrgGraph::Events::UnitRenamed then unit_fact("name", effective_on, @data.slice(:name))
    when OrgGraph::Events::UnitMoved then unit_fact("parent", effective_on, @data.slice(:parent_id))
    when OrgGraph::Events::UnitKindChanged then unit_fact("level", effective_on, @data.slice(:level_id))
    when OrgGraph::Events::UnitRetired then unit_retired
    when OrgGraph::Events::UnitReinstated then unit_reinstated
    when OrgGraph::Events::UnitSucceeded then succession
    when OrgGraph::Events::UnitOwnerAdded then owner(effective_on, { owner: true })
    when OrgGraph::Events::UnitOwnerRemoved then owner(effective_on + 1, nil)
    when OrgGraph::Events::TaxonomyDefined then taxonomy_defined
    when OrgGraph::Events::LevelProviderSet then kind(@data[:level_id]) { |value| value&.merge("provider" => @data[:provider]) }
    end
  end

  # ── Person facts ──

  def person_fact(fact, fields)
    revise(PERSON, @data[:person_id], fact) { |points| put(points, effective_on, @data.slice(*fields)) }
  end

  def person_recorded
    PERSON_FACTS.each_value do |fact, fields|
      person_fact(fact, fields) unless @data.values_at(*fields).all?(&:nil?)
    end
    started_on = date(@data[:started_on])
    status do |points|
      case @data[:employment_status]
      when "pending" then put_status(points, effective_on, "pending")
      when "employed" then put_status(points, started_on || effective_on, "employed")
      when "left"
        left_from = @data[:left_on] ? date(@data[:left_on]) + 1 : effective_on
        put_status(points, started_on, "employed") if started_on && started_on < left_from
        put_status(points, left_from, "left")
      end
    end
  end

  def person_joined
    status do |points|
      points.reject! { |point| status_of(point) == "pending" && point.on >= effective_on }
      put_status(points, effective_on, "employed")
    end
  end

  # A second leaving corrects the first, so it replaces the leaving it follows.
  # Whatever the person was after the new date, they have left by then. After
  # a return the leaving may withdraw it or bring it back, so the status is
  # folded again from the stream.
  def person_left
    return refold_status if @timeline.nil? && after_a_return?

    left_from = effective_on + 1
    status do |points|
      points.pop while points.last && status_of(points.last) == "left"
      points.reject! { |point| point.on > left_from }
      put_status(points, left_from, "left") unless status_of(value_point(points, left_from)) == "left"
    end
  end

  # Moves the start of the employment the person is in. A start date before
  # their latest leaving is an earlier spell's, which the return already dates.
  def start_date_changed
    started_on = date(@data[:started_on])
    status do |points|
      next unless points.last && status_of(points.last) == "employed"
      next if points.any? { |point| status_of(point) == "left" && point.on > started_on }

      spell = points.rindex { |point| status_of(point) != "employed" }&.+(1) || 0
      later = points[(spell + 1)..].select { |point| point.on > started_on }
      points.slice!(spell..)
      points.concat(later)
      points.reject! { |point| status_of(point) == "pending" && point.on >= started_on }
      put_status(points, started_on, "employed")
    end
  end

  # A return holds the person employed from its date, as the person
  # aggregate does, so it erases every point after that date: a leaving dated
  # ahead, one recorded with no date, and any absence a later leaving began.
  # After a return, the status is folded again from the stream, which drops
  # the returns that don't stand.
  def person_returned
    return refold_status if @timeline.nil? && after_a_return?

    status do |points|
      points.reject! { |point| point.on > effective_on }
      put_status(points, effective_on, "employed")
    end
  end

  def refold_status
    folded = self.class.new.status_points(status_events)
    status { |points| points.replace(folded) }
  end

  def after_a_return?
    return false unless status_events

    status_events[...-1].any?(OrgGraph::Events::PersonReturned)
  end

  # The person's status events up to this one, as rebuilding reads them too; nil when the stream doesn't hold it.
  def status_events
    return @status_events if defined?(@status_events)

    events = event_store.read.stream(EventStreamNaming.person_stream(@data[:person_id]))
                  .of_type(STATUS_EVENTS).to_a
    at = events.index { it.event_id == @event.event_id }
    @status_events = (events.take(at) + [ @event ] if at)
  end

  def status(&) = revise(PERSON, @data[:person_id], "employment_status", &)

  def put_status(points, from, employment_status) = put(points, from, { employment_status: })

  def status_of(point) = point&.value&.fetch("employment_status", nil)

  # ── Memberships ──

  def terms = @data.slice(:allocation, :role)

  # A period that begins on the day the one before it ended holds that day,
  # so the earlier period's end, marked on the day after, gives way to it.
  def membership(unit_id, from, value, enters: nil)
    revise(PERSON, @data[:person_id], "membership", key: unit_id) do |points|
      earlier_end = ->(point) { point.from == from + 1 && point.value.nil? }
      points.reject!(&earlier_end) if enters && points.any?(&earlier_end) && enters.call
      put(points, from, value)
    end
  end

  def enters_unit?
    OrgGraph::MembershipFold.through(@event).memberships.dig(@data[:unit_id], :entered_on).to_s == @data[:effective_on].to_s
  end

  def membership_moved
    membership(@data[:from_unit_id], effective_on, nil)
    membership(@data[:unit_id], effective_on, terms, enters: -> { true })
  end

  def membership_end_moved
    return if @data.values_at(:period_entered_by, :changed_back_id).any?(&:present?) && named_end_moved

    revise(PERSON, @data[:person_id], "membership", key: @data[:unit_id]) do |points|
      points.reject! { |point| point.from == date(@data[:was_on]) + 1 && point.value.nil? }
      put(points, effective_on + 1, nil)
    end
  end

  # An end move that names its period moves that period's end alone. Its
  # end was marked unless a later period began on its last day, and the new
  # end gives way to a later period that begins on or the day after it.
  # Returns false when it names none, so the end moves by its day.
  def named_end_moved
    fold = OrgGraph::MembershipFold.before(@event)
    return false unless fold.period_name(@event)

    unit_id = @data[:unit_id]
    periods = fold.periods.fetch(unit_id, [])
    period = fold.named_period(@event)
    return true unless period

    later = (periods.drop_while { !it.equal?(period) }.drop(1) + [ fold.memberships[unit_id] ].compact).map { date(it[:entered_on]) }
    was_on = date(period[:last])
    revise(PERSON, @data[:person_id], "membership", key: unit_id) do |points|
      points.reject! { |point| point.from == was_on + 1 && point.value.nil? } unless later.include?(was_on)
      put(points, effective_on + 1, nil) unless later.intersect?([ effective_on, effective_on + 1 ])
    end
    true
  end

  # ── Structure ──

  def unit_created
    unit_fact("name", effective_on, @data.slice(:name))
    unit_fact("parent", effective_on, @data.slice(:parent_id))
    unit_fact("level", effective_on, @data.slice(:level_id))
    unit_fact("status", effective_on, { status: "live" })
  end

  UNIT_CREATION_FACTS = %w[name parent level status].freeze

  # A retirement on its unit's first day that changes back the creation withdraws all the creation wrote,
  # as if the unit had never been; withdrawing that retirement learns the creation again.
  def unit_retired
    return UNIT_CREATION_FACTS.each { |fact| revise(UNIT, @data[:unit_id], fact, &:clear) } if withdrawn_creation

    unit_fact("status", effective_on + 1, { status: "retired", **@data.slice(:succession_id, :successor_ids) })
  end

  def unit_reinstated
    creation = withdrawn_creation(event_store.read.event(@data[:changed_back_id])) if @withdrawing
    return unit_fact("status", effective_on + 1, { status: "live" }) unless creation

    @data = creation.data
    unit_created
  rescue RubyEventStore::EventNotFound
    unit_fact("status", effective_on + 1, { status: "live" })
  end

  # The creation a same-day retirement changes back, read from the retirement.
  def withdrawn_creation(retirement = @event)
    return unless retirement.is_a?(OrgGraph::Events::UnitRetired) && retirement.data[:changed_back_id]

    creation = event_store.read.event(retirement.data[:changed_back_id])
    creation if creation.is_a?(OrgGraph::Events::UnitCreated) && creation.data[:effective_on] == retirement.data[:effective_on]
  rescue RubyEventStore::EventNotFound
    nil
  end

  def owner(from, value)
    revise(UNIT, @data[:unit_id], "owner", key: @data[:person_id]) { |points| put(points, from, value) }
  end

  def unit_fact(fact, from, value)
    revise(UNIT, @data[:unit_id], fact) { |points| put(points, from, value) }
  end

  def succession
    revise(SUCCESSION, @data[:succession_id], "succession") do |points|
      put(points, effective_on, @data.slice(:predecessor_ids, :successor_ids))
    end
  end

  # ── Kinds of unit ──

  # A kind of the top structure carries no structure_unit_id, so the values
  # projected before structures existed stay as they were.
  def taxonomy_defined
    levels = @data[:levels].map { |level| level.to_h.symbolize_keys }
    structure = @data[:structure_unit_id] ? { "structure_unit_id" => @data[:structure_unit_id] } : {}
    levels.each_with_index do |level, position|
      kind(level[:level_id]) do |value|
        { "name" => level[:name], "position" => position, "provider" => value&.fetch("provider") || OrgGraph::Taxonomy::ESPALIA,
          **level.slice(:parent_level_ids, :top).stringify_keys, **structure }
      end
    end
    removed = @data[:previous_levels].map { |level| level.to_h.symbolize_keys[:level_id] } - levels.pluck(:level_id)
    removed.each { |level_id| kind(level_id) { nil } }
  end

  # Yields the kind's latest value and records what the block returns, unless
  # it is unchanged.
  def kind(level_id)
    revise(LEVEL, level_id, "kind") do |points|
      latest = points.last
      value = yield(latest&.value)&.deep_stringify_keys
      next if value == latest&.value

      from = [ effective_on, latest&.from ].compact.max
      points.reject! { |point| point.from == from }
      points << Point.new(from, value, value&.fetch("provider"), @event.event_id)
    end
  end

  # ── Withdrawing a withdrawal ──

  # The events of the facts History folds again when a withdrawal is withdrawn.
  REFOLDED = (OrgGraph::MembershipFold::EVENTS + [ OrgGraph::Events::UnitOwnerAdded, OrgGraph::Events::UnitOwnerRemoved ]).freeze

  # Withdrawing a withdrawal brings back what it took, which the points left no longer hold, so each owner or
  # membership it touches is folded again from that fact's own events.
  def refolds?
    return false if @refolded || @timeline || @kinds || !@withdrawing || REFOLDED.none? { @event.is_a?(it) }

    original = read_event(@data[:changed_back_id])
    reversed = original.data[:changed_back_id].presence && read_event(original.data[:changed_back_id])
    reversed.present? && OrgGraph::Withdrawal.withdraws?(original.data[:effective_on], reversed.data[:effective_on])
  rescue RubyEventStore::EventNotFound
    false
  end

  def refold_facts
    refolded_facts.each do |(subject_type, subject_id, fact, key), events|
      refolded = {}
      standing(events).each { dup.fold_refolded(it, refolded) }
      rows = OrgFactPeriod.current.where(subject_type:, subject_id:, fact:, key:).order(:effective_from).to_a
      rewrite(rows, refolded.fetch([ subject_type, subject_id, fact, key ], []), subject_type:, subject_id:, fact:, key:)
    end
  end

  def refolded_facts
    store = event_store.read
    if @event.is_a?(OrgGraph::Events::UnitOwnerAdded) || @event.is_a?(OrgGraph::Events::UnitOwnerRemoved)
      owners = store.stream(EventStreamNaming.org_structure_stream).of_type(REFOLDED).to(@event.event_id).to_a << @event
      mine = owners.select { it.data.values_at(:unit_id, :person_id) == @data.values_at(:unit_id, :person_id) }
      return { [ UNIT, @data[:unit_id], "owner", @data[:person_id] ] => mine }
    end

    memberships = store.stream(EventStreamNaming.person_stream(@data[:person_id])).of_type(REFOLDED).to(@event.event_id).to_a << @event
    @data.values_at(:unit_id, :from_unit_id).compact.uniq.to_h do |unit_id|
      [ [ PERSON, @data[:person_id], "membership", unit_id ], memberships.select { it.data.values_at(:unit_id, :from_unit_id).include?(unit_id) } ]
    end
  end

  # The events left once each withdrawal of a withdrawal takes the withdrawal it reverses, with the change backs
  # traced to that and itself; newest first, one counts unless a later one that counts took it.
  def standing(events)
    reverses = events.to_h { [ it.event_id, it.data.values_at(:effective_on, :changed_back_id) ] }
    withdraws = ->(id) { (back = reverses.dig(id, 1)) && reverses.key?(back) && OrgGraph::Withdrawal.withdraws?(reverses.dig(id, 0), reverses.dig(back, 0)) }
    ids = events.map(&:event_id)
    nested = ids.each_with_index.filter_map do |id, index|
      back = reverses.dig(id, 1)
      next unless withdraws.(id) && withdraws.(back)

      [ id, ids.first(index + 1).select { |other| OrgGraph::Withdrawal.traced?(other, to: back) { reverses.dig(it, 1) } } ]
    end
    taken = nested.reverse.each_with_object(Set.new) { |(id, traced), out| out.merge(traced) unless out.include?(id) }
    events.reject { taken.include?(it.event_id) }
  end

  # ── Timelines ──

  # Yields the timeline the Org Graph now believes for one fact, as points in
  # date order, then writes the periods that changed.
  def revise(subject_type, subject_id, fact, key: "")
    return fold(fact) { yield it } if @timeline
    return fold_points(@kinds[subject_id] ||= []) { yield it } if @kinds
    return fold_points(@refolded[[ subject_type, subject_id, fact, key ]] ||= []) { yield it } if @refolded

    rows = OrgFactPeriod.current.where(subject_type:, subject_id:, fact:, key:).order(:effective_from).to_a
    points = rows.map { |row| Point.new(row.effective_from, row.value, row.provider, row.event_id) }
    withdraw(points)
    yield points
    rewrite(rows, points, subject_type:, subject_id:, fact:, key:)
  end

  def rewrite(rows, points, **subject)
    periods = periods(points)
    stale = rows.reject { |row| periods.delete(signature(row)) }
    supersede(stale)
    insert(periods, **subject)
  end

  def fold(fact)
    return unless fact == "employment_status"

    fold_points(@timeline) { yield it }
  end

  def fold_points(points)
    withdraw(points)
    yield points
  end

  # Withdrawing a change takes its own change backs and their restorations with it.
  def withdraw(points)
    points.reject! { |point| traced_to_withdrawn?(point.event_id) } if @withdrawing
  end

  def traced_to_withdrawn?(event_id)
    OrgGraph::Withdrawal.traced?(event_id, to: @data[:changed_back_id]) { changed_back_of(it) }
  end

  def changed_back_of(event_id)
    read_event(event_id)&.data&.dig(:changed_back_id)
  rescue RubyEventStore::EventNotFound
    nil
  end

  # A point on a date replaces any other there, as the later knowledge. A
  # change-back's own point is dropped when withdrawing the change already
  # leaves that value in effect.
  def put(points, from, value)
    value = value&.deep_stringify_keys
    return if @withdrawing && value_point(points, from)&.value == value

    points.reject! { |point| point.from == from }
    points << Point.new(from, value, @data[:provider], @event.event_id)
    points.sort_by!(&:on)
  end

  def value_point(points, day) = points.select { |point| point.on <= day }.max_by(&:on)

  def periods(points)
    points = points.sort_by(&:on)
    points.each_with_index.map do |point, index|
      [ point.from, points[index + 1]&.from, point.value, point.provider, point.event_id ]
    end
  end

  def signature(row) = [ row.effective_from, row.effective_to, row.value, row.provider, row.event_id ]

  def supersede(rows)
    return if rows.empty?

    OrgFactPeriod.where(id: rows.map(&:id))
                 .update_all(superseded_at: learned_at, superseded_by_event_id: @event.event_id)
  end

  def insert(periods, **subject)
    return if periods.empty?

    OrgFactPeriod.insert_all!(periods.map do |from, to, value, provider, event_id|
      { id: SecureRandom.uuid_v7, tenant_id: ActsAsTenant.current_tenant.id, **subject, value:, provider:,
        effective_from: from, effective_to: to, learned_at:, event_id:,
        learned_by_event_id: @event.event_id }
    end)
  end

  # ── Event ──

  # A corrected return and the start it settles are written in one append,
  # microseconds apart, so the settle is learned at its return's moment and no
  # cutoff falls between them. A settle written after anything else keeps its own.
  def learned_at
    @learned_at ||= settled_return&.timestamp || @event.timestamp
  end

  def settled_return
    return unless @event.is_a?(OrgGraph::Events::StartDateChanged) && @data[:settles_return]

    stream = event_store.read.stream(EventStreamNaming.person_stream(@data[:person_id]))
    before = stream.backward.from(@event.event_id).limit(1).first
    before if before&.event_id == @data[:settles_return]
  end

  def already_learned?(event)
    OrgFactPeriod.where(learned_by_event_id: event.event_id).or(OrgFactPeriod.where(superseded_by_event_id: event.event_id))
                 .exists?
  end

  # Reads the replay's store during a replay, and the app's otherwise, even for {.employment_status} folding events read from another.
  def withdraws_original?
    return false if @data[:changed_back_id].blank?

    original = read_event(@data[:changed_back_id])
    OrgGraph::Withdrawal.withdraws?(@data[:effective_on], original.data[:effective_on])
  rescue RubyEventStore::EventNotFound
    false
  end

  def read_event(event_id) = @known&.[](event_id) || event_store.read.event(event_id)

  def event_store = Projections::Replayer.event_store

  def effective_on = date(@data[:effective_on])

  def date(value) = value.presence && Date.iso8601(value.to_s)
end
