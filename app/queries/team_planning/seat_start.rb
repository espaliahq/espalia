# frozen_string_literal: true

# When an open seat starts: the one rule cost, capacity, the forecast and the
# headcount walk share ([#458](https://github.com/espaliahq/espalia/issues/458)).
#
# A seat starts on its position's target start, never before the day it
# opens, and not at all while recruiting is on hold. An undated seat starts
# the day it opens, as it always has in the plan's own figures; the forecast
# then holds it empty for the unit's time to hire.
#
# Capacity is a step's end state, so a seat has started in a step when its
# start falls on or before the step's last day. Cost prices the step's days
# from the start.
#
# @example
#   start = TeamPlanning::SeatStart.new(position)
#   start.held_in(Date.new(2027, 1, 1)..Date.new(2027, 3, 31)) # => 2027-02-15..2027-03-31
class TeamPlanning::SeatStart
  # Each open part of each position on a map: the FTE each leaver leaves,
  # opening the day after they go, whether they go in this step or went in
  # an earlier one, then the rest, opening when the position does. The parts
  # never add up to more than the position has open.
  #
  # @param map [TeamPlanning::Baseline::Map]
  # @return [Array<Array(TeamPlanning::Baseline::Position, Rational, SeatStart)>] position, open FTE and start
  def self.openings(map) = Seats.new(map).openings

  # Every position's seat on one map. Its parts run in the order they open:
  # this step's undated leavers, then what earlier steps' leavers left and
  # this step's dated leavers, by the day each opens, then the rest. Its
  # occupants take parts from the end of that list, people first, then
  # placeholders by id, and the parts left are its {#openings}.
  #
  # A placeholder is one hire, so it starts once every seat it is placed in
  # has opened and reached its target start, and every part it takes has
  # opened, whatever order its placements run in. A part it takes that opens
  # sooner stays an open seat until then ({#bridges}), so each day a seat
  # holds what it has, and never a leaver and their replacement both. While
  # any of its seats is on hold it never starts, and every part it takes
  # stays open, counting as its own seat does. Build it once per map: a
  # timeline asks about every placeholder on every step.
  class Seats
    # @return [Array<Array(TeamPlanning::Baseline::Position, Rational, SeatStart)>] the parts no occupant takes
    attr_reader :openings

    # @return [Array<Array(TeamPlanning::Baseline::Position, Rational, SeatStart)>] the parts a placeholder
    #   takes that open before it starts, each open until the day before
    attr_reader :bridges

    # @return [Hash{String => TeamPlanning::Baseline::Position}] the map's positions by id
    attr_reader :positions_by_id

    # @param map [TeamPlanning::Baseline::Map]
    def initialize(map)
      occupants = Hash.new { |hash, key| hash[key] = [] }
      map.people.each do |person|
        TeamPlanning::Baseline::Membership.shares(person.memberships).each do |placement, share, _|
          next unless placement.position_id && placement.position_id != person.backfill_id

          occupants[placement.position_id] << [ person, TeamPlanning::SeatStart.fte_of(person) * share ]
        end
      end
      leavers = map.people.select(&:leaving?).group_by(&:backfill_id)
      positions = map.positions.sort_by(&:id)
      taken = Hash.new { |hash, key| hash[key] = [] }
      @openings = positions.flat_map do |position|
        left, took = seat(position, occupants[position.id], leavers.fetch(position.id, []))
        took.each { |hire, parts| taken[hire] += parts }
        left
      end
      @positions_by_id = positions.index_by(&:id)
      @starts = taken.to_h { |hire, parts| [ hire.id, hire_start(hire, parts, @positions_by_id) ] }
      @bridges = taken.flat_map { |hire, parts| bridged(parts, @starts[hire.id]) }
    end

    # @param position [TeamPlanning::Baseline::Position] a seat the placeholder fills, for one placed in none on this map
    # @param member [TeamPlanning::Baseline::Member] the placeholder
    # @return [SeatStart]
    def placeholder(position, member) = @starts.fetch(member.id) { TeamPlanning::SeatStart.new(position) }

    private

    def seat(position, occupants, leavers)
      people, hires = occupants.partition { |person, _| !person.placeholder? }
      open = TeamPlanning::SeatStart.seat_fte(position) - people.sum(0r, &:last)
      parts = open.positive? ? parts(position, open, leavers) : []
      took = hires.sort_by { |hire, _| hire.id }.map { |hire, fte| [ hire, take(parts, fte) ] }
      [ parts, took ]
    end

    def take(parts, fte)
      took = []
      while fte.positive? && (part = parts.pop)
        position, open, start = part
        share = [ open, fte ].min
        took << [ position, share, start ]
        parts << [ position, open - share, start ] if open > share
        fte -= share
      end
      took
    end

    def parts(position, open, leavers)
      staying = leavers.map { [ TeamPlanning::SeatStart.fte_of(it), TeamPlanning::Events::DepartureSet.leaving_date(it.departure[:leaves_on])&.next_day ] }
      gone = position.vacated.map { [ Rational(it.fte.to_s), it.opens_on ] }
      parts = (gone + staying).sort_by { |_, opens_on| opens_on || Date.new(0) }.filter_map do |fte, opens_on|
        fte = [ fte, open ].min
        next unless fte.positive?

        open -= fte
        [ position, fte, TeamPlanning::SeatStart.new(position, opens_on:, known: true) ]
      end
      open.positive? ? parts << [ position, open, TeamPlanning::SeatStart.new(position) ] : parts
    end

    def hire_start(hire, parts, by_id)
      seats = hire.memberships.filter_map { by_id[it.position_id] if it.position_id }.uniq
      opens = [ *seats.flat_map { [ it.opened_on, it.target_start ] }, *parts.map { it.last.opens_on } ].compact.max
      TeamPlanning::SeatStart.new(seats.find { it.hiring_status == "on_hold" } || seats.min_by(&:id), opens_on: opens)
    end

    def bridged(parts, start)
      return parts if start.on_hold?

      from = start.planned or return []
      parts.filter_map do |position, fte, part|
        [ position, fte, TeamPlanning::SeatStart.new(position, opens_on: part.opens_on, ends_on: from - 1, known: part.known?) ] if part.planned.nil? || part.planned < from
      end
    end
  end

  # @param map [TeamPlanning::Baseline::Map]
  # @return [Array<TeamPlanning::Baseline::Position>] the open positions some
  #   part of which the plan doesn't date ({#dated?})
  def self.undated(map) = openings(map).reject { |_, _, start| start.dated? }.map(&:first).uniq

  # @param map [TeamPlanning::Baseline::Map]
  # @param position [TeamPlanning::Baseline::Position]
  # @return [Boolean] someone leaving in this step is linked to it; a leaver
  #   who went in an earlier step no longer counts
  def self.replacing?(map, position) = map.people.any? { it.leaving? && it.backfill_id == position.id }

  # @param map [TeamPlanning::Baseline::Map]
  # @return [Array<TeamPlanning::Baseline::Position>] the open positions some
  #   part of which waits for its leaver's leaving date ({#waiting?})
  def self.waiting(map) = openings(map).select { |_, _, start| start.waiting? }.map(&:first).uniq

  # Every write checks a position's FTE ({TeamPlanning::Events::PositionSet}),
  # so none should be missing; one that is counts as full time, as a
  # person's does.
  #
  # @param position [TeamPlanning::Baseline::Position]
  # @return [Rational]
  def self.seat_fte(position) = position.fte.blank? ? 1r : Rational(position.fte.to_s)

  # @param member [TeamPlanning::Baseline::Member]
  # @return [Rational] the FTE the plan counts, 1 when nobody knows it
  def self.fte_of(member)
    fte = member.planned_or_own(:fte)
    fte.nil? || fte == TeamPlanning::Baseline::UNKNOWN ? 1r : Rational(fte.to_s)
  end

  # @return [Date, nil] the day this part of the seat opens
  attr_reader :opens_on

  # @param position [TeamPlanning::Baseline::Position]
  # @param opens_on [Date, nil] the day this part of the seat opens; the position's own by default
  # @param ends_on [Date, nil] its last day open, when a placeholder takes it over
  # @param known [Boolean] a leaver sets the day, so the part needs no target
  #   start: the day after they go, or, while they have no leaving date, the
  #   day they are given one
  def initialize(position, opens_on: position.opened_on, ends_on: nil, known: false)
    @position = position
    @opens_on = opens_on
    @ends_on = ends_on
    @known = known
  end

  # @return [Boolean] the plan says when this part starts: by a target start,
  #   or by the leaver it replaces
  #   ([#475](https://github.com/espaliahq/espalia/issues/475))
  def dated? = @known || !@position.target_start.nil?

  # @return [Boolean] a leaver sets the day this part opens
  def known? = @known

  # @return [Boolean] a leaver sets the day but has no leaving date yet, and
  #   no target start dates the seat meanwhile
  def waiting? = @known && @opens_on.nil? && @position.target_start.nil?

  # @return [Boolean] recruiting is paused, so the seat stays empty
  def on_hold? = @position.hiring_status == "on_hold"

  # @return [Date, nil] the day the seat is filled from; nil for one filled
  #   from before any step, or never while on hold
  def planned = ([ @position.target_start, @opens_on ].compact.max unless on_hold?)

  # The day the seat takes a funded head from: its start, held or not, as a
  # head is committed budget while recruiting is paused
  # ([#475](https://github.com/espaliahq/espalia/issues/475)).
  #
  # @return [Date, nil] nil for one counted from before any step
  def counts_from = [ @position.target_start, @opens_on ].compact.max

  # @param time_to_hire [Integer] days
  # @param today [Date] the tenant's today: a seat still open can't have filled before it
  # @return [Date, nil] when an undated open seat is forecast to fill; nil
  #   when the plan dates it, or recruiting is on hold
  def forecast(time_to_hire:, today:)
    return if on_hold? || @position.target_start || @opens_on.nil?

    [ @opens_on + time_to_hire, today ].max
  end

  # @return [String] "on_hold", "target" or "opened"
  def basis
    return "on_hold" if on_hold?

    @position.target_start ? "target" : "opened"
  end

  # @param step [Range<Date>]
  # @return [Boolean] whether the seat has started by the step's last day
  def started_in?(step) = !on_hold? && (planned.nil? || planned <= step.end)

  # @param step [Range<Date>]
  # @return [Range<Date>, nil] the step's days from the start, nil for none
  def held_in(step)
    return unless started_in?(step)

    from, to = [ planned, step.begin ].compact.max, [ @ends_on, step.end ].compact.min
    from..to if from <= to
  end

  # @param step [Range<Date>]
  # @return [Boolean] whether a placeholder took this part over before the step's last day
  def ended_by?(step) = !@ends_on.nil? && @ends_on < step.end
end
