# frozen_string_literal: true

# The country a position matches budget lines and cost centre rules on
# ([#728](https://github.com/espaliahq/espalia/issues/728)), so
# {TeamPlanning::Funding} and {TeamPlanning::PositionCostCentres} never
# disagree.
#
# A backfill no one is really in post in takes its leaver's country, as the
# budget it draws on is the leaver's. Once someone is in post, it takes theirs,
# as their own cost line reads the cost centre entries there, and a leaver's
# country never stands in for one they lack. Of several leavers, the one with
# the largest FTE that has a country wins, ties falling to the map's order.
#
# @example
#   TeamPlanning::SeatLocation.new(map).of(position) # => Located(country: "GB", source: "leaver")
class TeamPlanning::SeatLocation
  # @!attribute country [String, nil]
  # @!attribute source [String, nil] "leaver", "occupant", or nil with no country
  Located = Data.define(:country, :source)

  NONE = Located.new(country: nil, source: nil)

  # @param held [Array<Array(TeamPlanning::Baseline::Person, TeamPlanning::Baseline::Membership)>] a position's occupants
  # @return [Boolean] whether a person, not a placeholder hire, holds it
  def self.in_post?(held) = held.any? { |person, _| !person.placeholder? }

  # @param held [Array<Array(TeamPlanning::Baseline::Person, TeamPlanning::Baseline::Membership)>] a position's occupants
  # @return [Array<TeamPlanning::Baseline::Person>] the largest allocation first
  def self.by_allocation(held) = held.sort_by { |person, place| [ -place.allocation.to_f, person.id ] }.map(&:first)

  # @param map [TeamPlanning::Baseline::Map]
  def initialize(map)
    @map = map
    @located = {}
  end

  # @param position [TeamPlanning::Baseline::Position]
  # @return [Located]
  def of(position)
    @located[position.id] ||= begin
      held = occupants.fetch(position.id, [])
      source, country = self.class.in_post?(held) ? [ "occupant", occupant_country(held) ] : [ "leaver", leaver_country(position) ]
      country.present? ? Located.new(country:, source:) : NONE
    end
  end

  # @param position [TeamPlanning::Baseline::Position]
  # @return [Boolean] see {.in_post?}
  def in_post?(position) = self.class.in_post?(occupants.fetch(position.id, []))

  private

  def occupants = @occupants ||= @map.occupants

  def occupant_country(held)
    self.class.by_allocation(held).map(&:country).find(&:present?)
  end

  def leaver_country(position)
    @backfills ||= @map.backfills
    @leavers ||= @map.departed.index_by(&:person_id).merge(@map.people.index_by(&:id))
    @backfills.fetch(position.id, []).filter_map { @leavers[it] }.each_with_index
              .sort_by { |leaver, order| [ -fte_of(leaver), order ] }.map { it.first.country }.find(&:present?)
  end

  def fte_of(leaver) = leaver.is_a?(TeamPlanning::Baseline::Departed) ? leaver.fte : TeamPlanning::SeatStart.fte_of(leaver)
end
