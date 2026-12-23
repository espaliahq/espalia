# frozen_string_literal: true

# A person's current memberships, folded from their membership events. The
# person aggregate and the Members projection both read memberships this way,
# so what a command checks against, the live member list and History agree.
#
# A set dated earlier than the terms held moves the start back and keeps the
# later terms. A change-back dated on the day of the change it reverses
# withdraws that change, as History does: the change and the change backs
# traced to it drop out, the rest is
# folded again, and the change-back counts only where it differs from the
# terms left in effect on its own date.
#
class OrgGraph::MembershipFold
  EVENTS = [
    OrgGraph::Events::MembershipSet, OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipMoved,
    OrgGraph::Events::MembershipEndMoved
  ].freeze

  # @return [Hash{String => Hash}] unit_id => allocation, role, provider, since, changed_on and
  #   entered_on (ISO dates), and entered_by, the id of the event that brought the person in:
  #   entered_on is the day they came into the unit, where since is carried from the unit they moved from
  attr_reader :memberships

  # @return [Hash{String => String}] unit_id => the last day of its last ended membership
  attr_reader :ends

  # @return [Hash{String => Array<Hash>}] unit_id => its ended memberships in order, each with since,
  #   changed_on, entered_on and last (ISO dates), entered_by and provider
  attr_reader :periods

  # Whether the event withdraws the change it reverses, by History's rule.
  #
  # @param event [RubyEventStore::Event]
  # @return [Boolean]
  def self.withdraws?(event)
    id = event.data[:changed_back_id]
    id.present? && Rails.configuration.event_store.read.event(id).data[:effective_on].to_s == event.data[:effective_on].to_s
  rescue RubyEventStore::EventNotFound
    false
  end

  # The person's memberships as their stream knew them up to and including `event`.
  #
  # @param event [RubyEventStore::Event] a membership event already in the person's stream
  # @return [OrgGraph::MembershipFold]
  def self.through(event) = before(event).tap { it.apply(event) }

  # The person's memberships as their stream knew them just before `event`.
  #
  # @param event [RubyEventStore::Event] a membership event already in the person's stream
  # @return [OrgGraph::MembershipFold]
  def self.before(event)
    earlier = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(event.data[:person_id]))
                   .of_type(EVENTS).to(event.event_id).to_a
    new.tap { |fold| earlier.each { fold.apply(it) } }
  end

  # @param memberships [Hash{String => Hash}] the state to continue from
  def initialize(memberships = {})
    @memberships = memberships
    @ends = {}
    @periods = {}
    @moved_periods = {}
    @log = []
    @applied = {}
  end

  # The ended period an end move names, by the first of these it carries:
  # the event that began the period; the cap it changes back, as the period
  # that cap moved; or, as end moves written before either, the day it ended.
  #
  # @param event [RubyEventStore::Event] a MembershipEndMoved
  # @return [Hash, nil]
  def named_period(event)
    return unless event.is_a?(OrgGraph::Events::MembershipEndMoved)

    data = event.data
    unit_periods = @periods.fetch(data[:unit_id], [])
    entered_by = period_name(event)
    return unit_periods.find { it[:entered_by] == entered_by } if entered_by

    unit_periods.find { it[:last] == data[:was_on].to_s } if data[:was_on].present?
  end

  # The id of the event that began the period an end move names, when it
  # names one by that or by the cap it changes back.
  #
  # @param event [RubyEventStore::Event] a MembershipEndMoved
  # @return [String, nil]
  def period_name(event)
    event.data[:period_entered_by].presence || @moved_periods[event.data[:changed_back_id]]
  end

  # @param event [RubyEventStore::Event] a membership event
  # @return [void]
  def apply(event)
    @applied[event.event_id] = event.data.slice(:effective_on, :changed_back_id)
    withdrawn = withdrawn_by(event)
    if withdrawn
      @log.reject! { traced_to?(it, withdrawn) }
      @memberships.clear
      @ends.clear
      @periods.clear
      @moved_periods.clear
      @log.each { step(it) }
      return if holds?(event)
    end

    @log << event
    step(event)
  end

  # The fold as it stands once a change back dated `on` of the change `id` applies: one dated on the change's
  # own day withdraws the change and the change backs traced to it. Any other leaves the fold as it is.
  #
  # @param id [String, nil] the event id the change back reverses
  # @param on [Date, String]
  # @return [OrgGraph::MembershipFold]
  def after_change_back(id, on)
    original = id.present? && @applied[id]
    return self unless original && original[:effective_on].to_s == on.to_s

    OrgGraph::MembershipFold.new.tap { |fold| @log.reject { traced_to?(it, id) }.each { fold.apply(it) } }
  end

  private

  # The id of the change the event withdraws, from every event applied, since one that changed nothing was never logged.
  def withdrawn_by(event)
    id = event.data[:changed_back_id]
    original = id.present? && @applied[id]
    id if original && original[:effective_on].to_s == event.data[:effective_on].to_s
  end

  # The withdrawn change, or a change back traced to it, which History withdraws with it.
  def traced_to?(event, withdrawn_id)
    id, seen = event.event_id, []
    while id && seen.exclude?(id)
      return true if id == withdrawn_id

      seen << id
      id = @applied.dig(id, :changed_back_id)
    end
    false
  end

  def holds?(event)
    data = event.data
    case event
    when OrgGraph::Events::MembershipSet
      as_of(data[:effective_on])[data[:unit_id]]&.slice(:allocation, :role) == data.slice(:allocation, :role)
    when OrgGraph::Events::MembershipEnded then !@memberships.key?(data[:unit_id])
    when OrgGraph::Events::MembershipMoved then !@memberships.key?(data[:from_unit_id]) && @memberships.key?(data[:unit_id])
    end
  end

  def as_of(on)
    on = on.to_s
    OrgGraph::MembershipFold.new.tap { |fold| @log.each { fold.apply(it) if it.data[:effective_on].to_s <= on } }.memberships
  end

  def step(event)
    data = event.data
    case event
    when OrgGraph::Events::MembershipSet then set(data, event.event_id)
    when OrgGraph::Events::MembershipEnded then finish(data[:unit_id], data[:effective_on])
    when OrgGraph::Events::MembershipMoved then move(data, event.event_id)
    when OrgGraph::Events::MembershipEndMoved then move_end(event)
    end
  end

  def set(data, event_id)
    current = @memberships[data[:unit_id]] || {}
    on = data[:effective_on].to_s
    terms = current[:changed_on].to_s > on ? current : data
    @memberships[data[:unit_id]] = terms.slice(:allocation, :role, :provider).merge(
      since: [ current[:since], on ].compact.min, changed_on: [ current[:changed_on], on ].compact.max,
      entered_on: [ current[:entered_on] || current[:since], on ].compact.min,
      entered_by: current.empty? ? event_id : current[:entered_by]
    )
  end

  def finish(unit_id, on)
    held = @memberships.delete(unit_id)
    @ends[unit_id] = on.to_s
    return unless held

    (@periods[unit_id] ||= []) << { since: held[:since].to_s, changed_on: held[:changed_on].to_s,
                                    entered_on: (held[:entered_on] || held[:since]).to_s, entered_by: held[:entered_by], last: on.to_s,
                                    provider: held[:provider] }
  end

  # A retirement can move the end of any period, so the latest end follows
  # only a move of the latest.
  def move_end(event)
    data = event.data
    unit_id = data[:unit_id]
    period = named_period(event)
    latest = if period_name(event)
      period && period.equal?(@periods[unit_id].last)
    else
      data[:was_on].blank? || @ends[unit_id] == data[:was_on].to_s
    end
    @moved_periods[event.event_id] = period[:entered_by] if period
    period&.store(:last, data[:effective_on].to_s)
    return if @memberships.key?(unit_id) || !latest

    @ends[unit_id] = data[:effective_on].to_s
  end

  def move(data, event_id)
    on = data[:effective_on].to_s
    since = @memberships[data[:from_unit_id]]&.fetch(:since) || on
    finish(data[:from_unit_id], on)
    @memberships[data[:unit_id]] = data.slice(:allocation, :role, :provider).merge(since: since, changed_on: on, entered_on: on,
                                                                                         entered_by: event_id)
  end
end
