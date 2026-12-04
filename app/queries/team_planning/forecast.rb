# frozen_string_literal: true

# What a scenario's forecast assumptions add to it, as rows per unit and step
# ([#351](https://github.com/espaliahq/espalia/issues/351)). Computed when
# read and never stored, so a row has no id, person or position: nothing can
# pin, clear, undo, note or approve it, and the change list never holds one.
#
# A step is the scenario's period, the unit cost and the timeline use. Today
# has no period, so it forecasts nothing: it is all actual.
#
# A kind reads the filled seats from the map and prices them through the
# caller's {Pricing}, so cost prices them under the caller's pay view and
# capacity under each seat's model. A caller that measures only one of the two
# leaves the other empty, and the rows then carry none of it.
#
# A step also reads the earlier steps on its timeline that can still reach it
# ([#381](https://github.com/espaliahq/espalia/issues/381)): a seat a leaver
# empties late in one step can stay empty into the next. The caller resolves
# and prices each of {.reaching} once and passes it in as a {Step}, so an
# earlier step's seats price as that step's map and the caller's pay view
# price them.
#
# @example
#   TeamPlanning::Forecast.new(aggregate:, scenario_id:, map:, earlier: {}).rows # => [Row, ...]
class TeamPlanning::Forecast
  # One assumption's addition to one unit in one step.
  #
  # @!attribute kind [String] the rule that forecast it
  # @!attribute unit_id [String, nil] nil for no unit
  # @!attribute cost_centre [String, nil] nil for no cost centre
  # @!attribute starts_on [Date]
  # @!attribute ends_on [Date]
  # @!attribute headcount [Rational] people added, or taken away when negative
  # @!attribute cost [Hash{String => Rational}] currency => amount over the step
  # @!attribute capacity [Hash{String => Rational}] capacity model => amount
  # @!attribute run_rate [Hash{String => Rational}] currency => what the headcount
  #   still changed on the step's last day costs a year
  # @!attribute base [Hash{String => Rational}, nil] the base pay, with no on-cost, of the seats in cost and of those
  #   cost leaves out because their on-cost is refused; nil when the kind gives none
  # @!attribute parts [Array<Part>] the open seats the row's cost comes from, when a kind names them
  Row = Data.define(:kind, :unit_id, :cost_centre, :starts_on, :ends_on, :headcount, :cost, :capacity, :run_rate, :base, :parts) do
    def initialize(base: nil, parts: [], **) = super
  end

  # One open seat's share of a row, so the budget can book it on that seat.
  #
  # @!attribute position_id [String]
  # @!attribute fte [Rational] the part of the seat that is open
  # @!attribute held [Range<Date>] the days the seat is held in the step, as cost prices it
  # @!attribute fills [Date] the first day the seat is forecast to be filled
  # @!attribute cost [Hash{String => Rational}] currency => what its empty days take away
  # @!attribute base [Hash{String => Rational}] its base pay, as {Row#base} counts it
  Part = Data.define(:position_id, :fte, :held, :fills, :cost, :base)

  # One person's place in a unit, in a seat they fill.
  #
  # @!attribute person_id [String]
  # @!attribute unit_id [String, nil] nil when the place is in no live unit
  # @!attribute cost_centre [String, nil] the person's own
  # @!attribute fte [Rational] their FTE times the place's share of it
  Filled = Data.define(:person_id, :unit_id, :cost_centre, :fte)

  # What one filled FTE in a unit's cost centre costs a year and delivers, on average.
  #
  # @!attribute cost [Hash{String => Rational}] currency => yearly amount
  # @!attribute capacity [Hash{String => Rational}] capacity model => amount
  # @!attribute base [Hash{String => Rational}] currency => yearly base pay, as {Row#base} counts it
  Average = Data.define(:cost, :capacity, :base) do
    def initialize(base: {}, **) = super
  end
  NO_AVERAGE = Average.new(cost: {}, capacity: {})

  # An open position's seat, priced as the caller measures it.
  #
  # @!attribute cost_centre [String, nil]
  # @!attribute cost [Hash{String => Rational}] currency => yearly amount per FTE
  # @!attribute capacity [Hash{String => Rational}] model => what an FTE of it delivers
  # @!attribute base [Hash{String => Rational}] currency => yearly base pay per FTE, as {Row#base} counts it
  Open = Data.define(:cost_centre, :cost, :capacity, :base) do
    def initialize(cost_centre: nil, cost: {}, capacity: {}, base: {}) = super
  end

  # Each filled place priced as the caller measures it, keyed by person id and
  # unit id, and each open seat by position id. A place missing from a hash
  # adds nothing, as an unpriced seat adds nothing to the actual figure.
  #
  # @!attribute cost [Hash{Array(String, String) => Hash{String => Rational}}] currency => yearly amount per FTE
  # @!attribute capacity [Hash{Array(String, String) => Hash{String => Rational}}] model => what the place delivers
  # @!attribute open [Hash{String => Open}] by position id
  # @!attribute base [Hash{Array(String, String) => Hash{String => Rational}}] currency => yearly base pay per FTE,
  #   as {Row#base} counts it
  Pricing = Data.define(:cost, :capacity, :open, :base) do
    def initialize(cost: {}, capacity: {}, open: {}, base: {}) = super
  end

  # An earlier step on the timeline, resolved and priced as the caller sees it.
  #
  # @!attribute map [TeamPlanning::Baseline::Map] the step's resolved map
  # @!attribute pricing [Pricing] its filled places, priced as the caller sees them
  Step = Data.define(:map, :pricing)

  # What a kind reads to forecast one step.
  #
  # @!attribute kind [Class<TeamPlanning::ForecastKind>]
  # @!attribute map [TeamPlanning::Baseline::Map] the scenario's resolved map
  # @!attribute step [Range<Date>]
  # @!attribute covered [Set<String>] subjects a planned change in the scenario's chain sets
  # @!attribute filled [Array<Filled>] places in filled seats: not a planned leaver's or a placeholder's
  # @!attribute averages [Hash{Array(String, String) => Average}] by unit and cost centre
  # @!attribute earlier [Array<Frame>] the earlier steps that reach this one, in timeline order
  # @!attribute open [Hash{String => Open}] the open seats, priced, by position id
  # @!attribute today [Date] the tenant's today, or the day an archived plan was archived
  Frame = Data.define(:kind, :map, :step, :covered, :filled, :averages, :earlier, :open, :today) do
    def initialize(filled: [], averages: {}, earlier: [], open: {}, **) = super

    # @param unit_id [String, nil]
    # @param cost_centre [String, nil]
    # @return [Average] what a filled FTE of the unit's cost centre costs and delivers
    def average(unit_id, cost_centre) = averages.fetch([ unit_id, cost_centre ], NO_AVERAGE)

    # @param subject_id [String] a person, position or unit
    # @return [Boolean] whether a planned change already says what happens to it
    def covered?(subject_id) = covered.include?(subject_id)

    # @param unit_id [String, nil]
    # @return [Hash] the kind's rule as it resolves at that unit
    def rule_at(unit_id) = map.rule(kind.rule_name, unit_id:)

    # @return [Row] a row of this kind for this step
    def row(unit_id:, cost_centre: nil, headcount: 0r, cost: {}, capacity: {}, run_rate: {}, base: nil, parts: [])
      Row.new(kind: kind.rule_name, unit_id:, cost_centre:, starts_on: step.begin, ends_on: step.end, headcount:, cost:, capacity:, run_rate:, base:, parts:)
    end
  end

  # @param aggregate [TeamPlanning::PlanAggregate]
  # @param scenario_id [String] a scenario, or the plan's id for Today
  # @param map [TeamPlanning::Baseline::Map] the scenario's resolved map
  # @param pricing [Pricing] the scenario's filled places, priced as the caller sees them
  # @param earlier [Hash{String => Step}] the earlier steps that can reach this one ({.reaching}), by scenario id
  # @param today [Date] the tenant's today, or the day an archived plan was archived
  def initialize(aggregate:, scenario_id:, map:, earlier:, pricing: Pricing.new, today: Tenant.today)
    @aggregate = aggregate
    @today = today
    @scenario_id = scenario_id
    @map = map
    @pricing = pricing
    @earlier = earlier
  end

  # The steps before this one on its timeline that a forecast kind could
  # carry from: those ending within the kind's {TeamPlanning::ForecastKind.reach}
  # of its start. The reach reads the rule values the tenant's defaults and the
  # step's own chain could set, so nothing is resolved to choose.
  #
  # @param aggregate [TeamPlanning::PlanAggregate]
  # @param scenario_id [String]
  # @param defaults [Hash{String => Hash}] the tenant's rule defaults
  # @return [Array<String>] scenario ids, in timeline order
  def self.reaching(aggregate, scenario_id, defaults:)
    step = aggregate.period_of(scenario_id) or return []

    aggregate.timeline_path(scenario_id).select do |id|
      period = aggregate.period_of(id)
      next false unless period && period.begin < step.begin

      values = rule_values(aggregate, id, defaults)
      TeamPlanning::RuleKinds.forecasts.filter_map { it.reach(values) }.any? { period.end + it >= step.begin }
    end
  end

  # @return [Hash{String => Array<Hash>}] rule name => every value set along the chain, with the default
  def self.rule_values(aggregate, scenario_id, defaults)
    values = defaults.transform_values { [ it ] }
    aggregate.resolution_chain(scenario_id).flat_map { aggregate.changes_in(it) }.grep(TeamPlanning::Events::RuleSet).each do |change|
      (values[change.data[:rule].to_s] ||= []) << change.data[:value].to_h.stringify_keys
    end
    values
  end
  private_class_method :rule_values

  # Today has no period, so no rows; nor has an id the plan doesn't hold, so a
  # caller resolves the scenario first.
  #
  # @return [Array<Row>] every forecast kind's rows, by kind, unit and step
  def rows
    step = TeamPlanning::FiguredPeriod.for(@aggregate, @scenario_id, @map)&.period or return []

    earlier = @earlier.map { |id, reached| frame(id, TeamPlanning::FiguredPeriod.for(@aggregate, id, reached.map).period, reached.map, reached.pricing) }
    own = frame(@scenario_id, step, @map, @pricing)
    TeamPlanning::RuleKinds.forecasts.flat_map do |kind|
      kind.forecast(own.with(kind:, earlier: earlier.map { it.with(kind:) })).each do |row|
        raise ArgumentError, "#{kind} forecast something other than a row" unless row.is_a?(Row)
      end
    end
  end

  private

  def frame(scenario_id, step, map, pricing)
    covered = @aggregate.resolution_chain(scenario_id).flat_map { @aggregate.changes_in(it) }.to_set { it.data[:subject_id] }
    filled = filled_places(map)
    Frame.new(kind: nil, map:, step:, covered:, filled:, averages: averages(filled, pricing), open: pricing.open, today: @today)
  end

  # A filled seat is a person's: an open position fills none. A planned leaver
  # and a placeholder hire are left out, as the plan already says what happens
  # to them; a change to pay, level or place keeps the seat filled. A person's
  # places share their FTE as cost shares it, and a place outside a scoped
  # plan drops out as it does from cost.
  def filled_places(map)
    live = map.units.to_set(&:id)
    map.people.reject { it.leaving? || it.placeholder? }.flat_map do |person|
      fte = Rational(person.fte_or_one.to_s)
      places = TeamPlanning::Baseline::Membership.shares(person.memberships)
      weight = places.sum(0r) { Rational(it[1].to_s) }
      cost_centre = person.cost_centre.presence
      next [ Filled.new(person_id: person.id, unit_id: nil, cost_centre:, fte:) ] unless weight.positive?

      away = map.outside_places(person)
      places.reject { |placement, _| away.include?(placement) }.map do |placement, share, _|
        Filled.new(person_id: person.id, unit_id: live.include?(placement.unit_id) ? placement.unit_id : nil, cost_centre:,
                   fte: fte * Rational(share.to_s) / weight)
      end
    end
  end

  # Each unit and cost centre's figures over all its filled FTE, as attrition
  # sizes each row from that cost centre's own FTE. An unpriced place adds to
  # the FTE and nothing to the figure, so attrition never takes away more than
  # the actual figure holds.
  def averages(filled, pricing)
    filled.group_by { [ it.unit_id, it.cost_centre ] }.transform_values do |places|
      fte = places.sum(0r, &:fte)
      cost = places.map { |place| pricing.cost.fetch([ place.person_id, place.unit_id ], {}).transform_values { it * place.fte } }
      base = places.map { |place| pricing.base.fetch([ place.person_id, place.unit_id ], {}).transform_values { it * place.fte } }
      capacity = places.uniq { [ it.person_id, it.unit_id ] }.map { |place| pricing.capacity.fetch([ place.person_id, place.unit_id ], {}) }
      Average.new(cost: average(cost, fte), capacity: average(capacity, fte), base: average(base, fte))
    end
  end

  def average(totals, fte)
    return {} unless fte.positive?

    totals.flat_map(&:to_a).group_by(&:first).transform_values { |pairs| pairs.sum(0r, &:last) / fte }.sort.to_h
  end
end
