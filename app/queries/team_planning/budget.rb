# frozen_string_literal: true

# The four numbers a planner compares for a scenario: what its budget lines
# approve, what its positions draw on them, what is left, and what no line
# covers ([#369](https://github.com/espaliahq/espalia/issues/369)).
#
# Money comes from the seat lines {TeamPlanning::Cost} prices, so it follows
# the caller's pay view, and draws come from {TeamPlanning::Funding}. Each
# priced seat in a position goes to the lines its position draws on, at each
# draw's share and for the days of the seat each line's period covers; the
# rest of it is unfunded, as is a seat in no position.
#
# A forecast row that adds money names no seat, so it is unfunded, counted as
# its kind prices it. A FORECAST saving is booked on seats instead, so it
# never makes a figure negative. A hiring lag shrinks its own open seat, which
# then draws only from the day it fills; what the seat can't take never moves
# to another. Attrition spreads over the filled, priced seats of its unit
# whose holders sit in its cost centre and currency, in proportion to their
# money; a seat takes at most what it costs, and the rest passes to the
# others. Its cost centre is the row's, which is the leaver's, while a seat's
# money files under the seat's own. A seat with no money takes nothing. What
# no seat takes is `unbooked`, zero or less, and never inside unfunded or
# spent. On an inclusive basis, funded plus unfunded plus unbooked is the cost
# read's total, per currency. On a base-only one, a row is weighed in each
# currency on the base it gives there, and a lag on each part's own. A seat
# takes a saving scaled to its base, and what no seat takes is unbooked at
# that base. So when every row and part gives a base in a currency, funded
# plus unfunded plus unbooked there is base pay plus the forecast's base
# share. A row or part with no base in a currency is weighed there with
# on-cost. A seat still books its saving at the seat's own base share. Seats
# at EUR 150,000 base and 165,000 with on-cost book a 55,000 saving as 50,000
# off their base. Only what such a row adds, and what no seat takes of its
# saving, counts whole, on-cost included, and sets `forecast_on_cost`.
# A seat no band prices counts in head count and is listed under `unpriced`,
# with no money.
#
# Approved is a line's amount, made yearly, over the days its period overlaps
# the scenario's, out of a 365-day year as the cost read counts. A line with
# no amount approves none, never zero. Money keeps its currency: a line drawn
# on in another currency is flagged and never converted, and has no remaining
# amount, as approved less the part in its own currency would overstate it.
# A remaining total leaves such a line out and names it, so it is never read
# as complete when it isn't. Only the grand totals convert, to the reference
# currency at the period's start. A line whose period misses the scenario's
# counts no heads, as it approves no money.
#
# Lines and cost centres carry all four numbers; a line's cost centre is the
# one it was approved for. Units carry funded and unfunded only, as no line
# is approved for a unit. Unfunded money goes to the seat's own cost centre,
# and unfunded head count to the position's. A line or cost centre counts
# each position drawing on it once, at the FTE it draws; the plan's total
# counts the positions funded whole, as {TeamPlanning::Funding} does, so
# funded and unfunded add up to every position.
#
# The {TeamPlanning::RuleKinds::BudgetStrictness} rule says where the budget
# is held ([#384](https://github.com/espaliahq/espalia/issues/384)): each
# line, each cost centre or the organisation's total carries `over`, and the
# others carry none. A figure is over in a currency it spends more of than
# its lines approve, and over on heads when it holds more FTE than they
# count. A cost centre or the organisation spends its unfunded money and
# heads too, forecast rows' headcount among them. Money is never converted
# to judge it: a currency no line approves is listed as mismatched, not
# counted for or against.
#
# A budget line's amount is pay ([#367](https://github.com/espaliahq/espalia/issues/367)),
# so a reader without the plan's see-pay right gets every head count and no
# money: each money figure is nil, `over` judges heads alone and nothing is
# mismatched, so a line with a hidden amount reads exactly as one with none.
#
# @example
#   TeamPlanning::Budget.new(context:, plan:, scenario_id:).call.totals
class TeamPlanning::Budget
  # @!attribute positions [Integer]
  # @!attribute fte [Rational]
  Heads = Data.define(:positions, :fte) do
    # @return [Heads]
    def +(other) = Heads.new(positions: positions + other.positions, fte: fte + other.fte)
  end

  NO_HEADS = Heads.new(positions: 0, fte: 0r)

  # Whether a figure at the strictness rule's scope spends more than its budget.
  #
  # @!attribute money [Array<String>, nil] the currencies it is over in; nil when money isn't limited or
  #   no line approves an amount
  # @!attribute heads [Boolean, nil] whether its FTE passes its head count; nil when heads aren't
  #   limited or no line states a head count
  # @!attribute mismatched [Array<String>] currencies it spends in that no line approves, never judged
  # @!attribute heads_by [Rational, nil] the FTE past its head count, when heads says it passes
  Over = Data.define(:money, :heads, :mismatched, :heads_by) do
    def initialize(heads_by: nil, **) = super
  end

  # One budget line's four numbers.
  #
  # @!attribute line [TeamPlanning::Baseline::BudgetLine]
  # @!attribute approved [Rational, nil] in the line's currency over the overlap; nil with no amount
  # @!attribute funded [Hash{String => Rational}] currency => what its draws cost
  # @!attribute funded_heads [Heads] the positions drawing on it, and the FTE they draw
  # @!attribute remaining [Rational, nil] approved less funded; nil with no amount or a mismatched currency
  # @!attribute remaining_head_count [Rational, nil] the head count less the FTE drawn
  # @!attribute mismatched [Array<String>] the other currencies its positions cost in
  # @!attribute over [Over, nil] when the strictness rule holds each line
  Line = Data.define(:line, :approved, :funded, :funded_heads, :remaining, :remaining_head_count, :mismatched, :over)

  # @!attribute approved [TeamPlanning::Cost::Sum]
  # @!attribute head_count [Rational, nil] nil when no line states one
  # @!attribute funded [TeamPlanning::Cost::Sum]
  # @!attribute funded_heads [Heads]
  # @!attribute remaining [TeamPlanning::Cost::Sum]
  # @!attribute remaining_left_out [Array<String>] ids of lines with an amount but no remaining, for a mismatched currency
  # @!attribute remaining_head_count [Rational, nil]
  # @!attribute unfunded [TeamPlanning::Cost::Sum]
  # @!attribute unfunded_heads [Heads]
  # @!attribute unbooked [TeamPlanning::Cost::Sum] the forecast saving no seat could take, zero or less
  # @!attribute over [Over, nil] when the strictness rule holds the budget at this figure
  Totals = Data.define(:approved, :head_count, :funded, :funded_heads, :remaining, :remaining_left_out, :remaining_head_count,
                       :unfunded, :unfunded_heads, :unbooked, :over)

  # @!attribute funded [TeamPlanning::Cost::Sum]
  # @!attribute funded_heads [Heads]
  # @!attribute unfunded [TeamPlanning::Cost::Sum]
  # @!attribute unfunded_heads [Heads]
  # @!attribute unbooked [TeamPlanning::Cost::Sum] the forecast saving no seat could take, zero or less
  UnitTotals = Data.define(:funded, :funded_heads, :unfunded, :unfunded_heads, :unbooked)

  # A position with a seat no band prices.
  #
  # @!attribute position_id [String]
  # @!attribute unit_id [String, nil]
  # @!attribute reasons [Array<String>] {TeamPlanning::Cost::REASONS} keys
  # @!attribute budget_line_ids [Array<String>] the held lines it draws on
  Unpriced = Data.define(:position_id, :unit_id, :reasons, :budget_line_ids)

  # @!attribute basis [String] a {TeamPlanning::RuleKinds::BudgetBasis::BASES} entry
  # @!attribute strictness [Hash] the {TeamPlanning::RuleKinds::BudgetStrictness} value
  # @!attribute period [Range<Date>] as {TeamPlanning::FiguredPeriod} figures it
  # @!attribute open_ended [Boolean] whether the step has no end date, so the period runs to the horizon
  # @!attribute horizon_months [Integer, nil] the months shown, for an open step
  # @!attribute pay_view [String] the cost read's
  # @!attribute reference_currency [String, nil]
  # @!attribute lines [Array<Line>] by line id
  # @!attribute cost_centres [Hash{String, nil => Totals}] nil for no cost centre
  # @!attribute units [Hash{String, nil => UnitTotals}] nil for a seat in no live unit, as the cost read files it
  # @!attribute totals [Totals]
  # @!attribute forecast [TeamPlanning::Cost::Sum] what forecast rows add to unfunded; a saving is booked on seats instead
  # @!attribute forecast_on_cost [Boolean] whether a base_only budget counts some forecast money with its
  #   on-cost, as a forecast row gave no base pay in that currency to count instead
  # @!attribute unpriced [Array<Unpriced>]
  # @!attribute funding [TeamPlanning::Funding::Report] the funding read these figures rest on
  # @!attribute seats [Array<TeamPlanning::Cost::Line>] the scenario's seat lines, priced as the viewer
  # @!attribute money [Boolean] whether the reader may see budget money; when false every money figure is nil
  Report = Data.define(:basis, :strictness, :period, :open_ended, :horizon_months, :pay_view, :reference_currency, :lines, :cost_centres, :units, :totals, :forecast,
                       :forecast_on_cost, :unpriced, :funding, :seats, :money)

  # @param context [AuthorizationContext]
  # @param plan [TeamPlanningPlan]
  # @return [Boolean] whether the reader may see what budget lines approve, as they may see pay
  def self.money_shown?(context:, plan:) = PlanPolicy.new(context, plan).see_pay?

  # @param context [AuthorizationContext]
  # @param plan [TeamPlanningPlan]
  # @param scenario_id [String] a scenario, never the root, which has no period
  # @param repository [TeamPlanning::Repository]
  # @param aggregate [TeamPlanning::PlanAggregate, nil] the plan, already loaded
  # @param shared [TeamPlanning::Resolution::Shared, nil] the scenario, already
  #   resolved over that aggregate for this viewer
  # @param cost [TeamPlanning::Cost::Report, nil] the scenario, already priced for this viewer. The caller
  #   must pass a report priced from the same loaded plan as this read.
  # @raise [ArgumentError] when shared was resolved, or cost priced, for another viewer, plan or scenario
  def initialize(context:, plan:, scenario_id:, repository: TeamPlanning::Repository.new, aggregate: nil, shared: nil, cost: nil)
    @context = context
    @plan = plan
    @scenario_id = scenario_id
    @repository = repository
    @aggregate = aggregate
    @shared = shared&.for!(context, plan, scenario_id)
    raise ArgumentError, "This cost was priced for another viewer, plan or scenario" if cost && cost.priced_for != TeamPlanning::Resolution::Shared.key(context, plan, scenario_id)

    @cost = cost
  end

  # @return [Report]
  # @raise [Pundit::NotAuthorizedError] when the caller can't open the plan or see the Org Graph
  # @raise [TeamPlanning::Error] for the root, or a scenario the plan doesn't have
  def call
    aggregate = @aggregate || @repository.load_plan(@plan.id)
    raise TeamPlanning::Error, "No such scenario" unless aggregate.scenario?(@scenario_id)
    raise TeamPlanning::Error, TeamPlanning::Funding::NO_PERIOD if @scenario_id == @plan.id

    shared = @shared || TeamPlanning::Resolution.new(context: @context, plan: @plan, scenario_id: @scenario_id, repository: @repository).shared(aggregate).first
    reads = { context: @context, plan: @plan, scenario_id: @scenario_id, repository: @repository, aggregate:, shared: }
    funding = TeamPlanning::Funding.new(**reads).call
    cost = @cost || TeamPlanning::Cost.new(**reads).call(at_end: false, baseline: false)
    @period = funding.period
    @reference = cost.reference_currency
    @factors = {}
    @inputs = TeamPlanning::PricingInputs.for(@plan, repository: @repository)
    @inclusive = TeamPlanning::RuleKinds::BudgetBasis.inclusive?(funding.map.rule(TeamPlanning::RuleKinds::BudgetBasis.rule_name))
    @strictness = funding.strictness
    @funded = funding.positions.index_by { it.position.id }
    @budget_lines = funding.map.budget_lines.index_by(&:id)
    @by_line = funding.by_line
    @people = cost.scenario.map.people.index_by(&:id)
    @live = funding.map.units.to_set(&:id)
    split(cost.scenario.lines, cost.forecast.rows)
    lines = funding.map.budget_lines.sort_by(&:id).map { line(it, @by_line.fetch(it.id, [])) }
    report = Report.new(basis: @inclusive ? "inclusive" : "base_only", strictness: @strictness, period: @period, open_ended: funding.open_ended,
                        horizon_months: funding.horizon_months, pay_view: cost.pay_view, reference_currency: @reference,
                        lines:, cost_centres: cost_centres(lines, funding, cost.forecast), units: units(funding),
                        totals: totals(lines, funding, cost.forecast),
                        forecast: converted(@added.values.reduce({}) { |sum, money| add(sum, money) }), forecast_on_cost: @on_cost,
                        unpriced: unpriced(cost.scenario.lines), funding:, seats: cost.scenario.lines, money: true)
    self.class.money_shown?(context: @context, plan: @plan) ? report : withheld(report)
  end

  private

  def withheld(report)
    report.with(money: false, forecast: nil, forecast_on_cost: nil,
                lines: report.lines.map { it.with(approved: nil, funded: nil, remaining: nil, mismatched: [], over: heads_only(it.over)) },
                cost_centres: report.cost_centres.transform_values { totals_without_money(it) },
                units: report.units.transform_values { it.with(funded: nil, unfunded: nil, unbooked: nil) },
                totals: totals_without_money(report.totals))
  end

  def totals_without_money(totals)
    totals.with(approved: nil, funded: nil, remaining: nil, remaining_left_out: [], unfunded: nil, unbooked: nil, over: heads_only(totals.over))
  end

  def heads_only(over) = over&.with(money: nil, mismatched: [])

  # Each priced seat's money, less the forecast savings booked on it, split
  # into what each held draw funds and what is left unfunded, by line, unit
  # and the seat's cost centre.
  def split(seats, rows)
    @drawn = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @drawn_by_unit = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @unfunded_by_unit = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @unfunded_by_cost_centre = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @added = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @added_by_unit = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @unbooked_by_unit = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @unbooked_by_cost_centre = Hash.new { |hash, key| hash[key] = Hash.new(0r) }
    @on_cost = false
    @lagged = Set.new
    @seats = seats.select { priced?(it) }.map { Booked.new(it, @inclusive) }
    rows.each { book(it) }
    @seats.each { draw(it) }
  end

  # A priced seat and what is left of it once forecast savings are booked:
  # its money on the budget's basis, the same with on-cost for weighing a
  # saving, and the first day it is filled.
  class Booked
    attr_reader :seat, :money, :inclusive, :from

    def initialize(seat, inclusive)
      @seat = seat
      @inclusive = seat.amount || seat.base
      @money = inclusive ? @inclusive : seat.base
      @from = seat.held&.begin
    end

    # Takes up to the saving from what is left of the seat, measured on
    # base pay when `base`, else with on-cost, and the same share of the
    # other, so the two stay in step. A seat with nothing left takes nothing.
    #
    # @return [Rational] the part of the saving taken
    def take(saving, fills: nil, base: false)
      @from = [ @from, fills ].max if fills && @from
      held = base ? @money : @inclusive
      taken = [ saving, held ].min
      return 0r unless taken.positive?

      kept = 1 - (taken / held)
      @money *= kept
      @inclusive *= kept
      taken
    end

    # @return [Range<Date>, nil] the days the seat is held and filled
    def filled = seat.held && (@from..seat.held.end)
  end

  # A forecast row adds to unfunded, or takes a saving off the seats it
  # names: a lag its open seat, attrition the filled seats of its unit and
  # cost centre. What no seat takes is unbooked, never unfunded. A base_only
  # budget reads the row's base in each currency it gives one, which can be a
  # currency its cost doesn't name, as a seat whose on-cost is refused has
  # base pay alone; in a currency it gives no base, it reads the cost.
  def book(row)
    currencies = @inclusive || row.base.nil? ? row.cost.keys : row.cost.keys | row.base.keys
    currencies.each do |currency|
      amount, base = measured(row, currency)
      next if amount.zero?

      if amount.positive?
        @on_cost = true unless @inclusive || base
        @added[row.cost_centre][currency] += amount
        @added_by_unit[live_unit(row)][currency] += amount
      elsif row.parts.any?
        row.parts.each { lag(row, it, currency) }
      else
        spread(row, currency, -amount, base:)
      end
    end
  end

  # A row's or a part's money in one currency on the budget's basis, and
  # whether it is base pay alone.
  def measured(figures, currency)
    return [ figures.base[currency], true ] if !@inclusive && figures.base&.key?(currency)

    [ figures.cost.fetch(currency, 0r), false ]
  end

  # A lag stays on its own seat, from the day the seat is held to the day
  # before it fills; what that seat can't take is never moved to another.
  # Two parts of one position can open the same day, so each takes a seat
  # no earlier part took.
  def lag(row, part, currency)
    amount, base = measured(part, currency)
    saving = -amount
    return unless saving.positive?

    booked = @seats.find do
      !@lagged.include?(it) && it.seat.kind == "position" && it.seat.position_id == part.position_id &&
        it.seat.fte == part.fte && it.seat.held == part.held && it.seat.currency == currency
    end
    @lagged << booked if booked
    taken = booked ? booked.take(saving, fills: part.fills, base:) : 0r
    unbooked(row, currency, saving - taken, base:)
  end

  # Attrition names a unit and its leavers' own cost centre, not a seat, so
  # the saving goes over the filled seats there in proportion to what is left
  # of each. A seat never takes more than what is left of it, and only when
  # the saving passes them all does any go unbooked. A base saving goes over
  # the seats' base pay, so what they take adds up to it exactly; any other
  # goes over their money with on-cost, and each seat takes its own base share
  # of what it books, as {Booked#take} does.
  def spread(row, currency, saving, base:)
    held = base ? :money : :inclusive
    seats = @seats.select { filled_by?(it, row, currency) && it.public_send(held).positive? }
    left = seats.sum(0r, &held)
    shares = seats.map { [ it, saving >= left ? it.public_send(held) : saving * it.public_send(held) / left ] }
    taken = shares.sum(0r) { |seat, share| seat.take(share, base:) }
    unbooked(row, currency, saving - taken, base:)
  end

  def filled_by?(booked, row, currency)
    seat = booked.seat
    person = @people[seat.seat_id] if seat.kind == "person"
    person && !person.leaving? && !person.placeholder? && seat.currency == currency && seat.unit_id == live_unit(row) &&
      person.cost_centre.presence == row.cost_centre
  end

  # What is left of a saving, on the basis it was booked on: with on-cost,
  # on a base_only budget, when it gave no base.
  def unbooked(row, currency, left, base:)
    return unless left.positive?

    @on_cost = true unless @inclusive || base
    @unbooked_by_unit[live_unit(row)][currency] -= left
    @unbooked_by_cost_centre[row.cost_centre][currency] -= left
  end

  # A row carried from an earlier step keeps the id of a unit this step
  # no longer has; cost counts it under no unit, and so does this. A row with
  # no live unit is booked over the filled seats the step counts under no
  # unit, in its cost centre and currency.
  def live_unit(row) = (row.unit_id if @live.include?(row.unit_id))

  def draw(booked)
    seat = booked.seat
    money = booked.money
    funded = @funded[seat.position_id] if seat.position_id
    draws = funded ? funded.draws.select(&:held) : []
    drawn = draws.sum(0r) do |draw|
      part = money * draw.share * covered(@budget_lines[draw.budget_line_id], booked.filled)
      next part if part.zero?

      @drawn[draw.budget_line_id][seat.currency] += part
      @drawn_by_unit[seat.unit_id][seat.currency] += part
      part
    end
    left = money - drawn
    return if left.zero?

    @unfunded_by_unit[seat.unit_id][seat.currency] += left
    @unfunded_by_cost_centre[seat.cost_centre][seat.currency] += left
  end

  # The share of a seat's filled days a line's period covers, so a line
  # approved for January funds none of what February and March cost, nor a
  # line approved only for the days a seat is forecast empty.
  def covered(budget_line, days)
    return 0r unless budget_line && days && days.end >= days.begin

    first = [ budget_line.starts_on, days.begin ].max
    last = [ budget_line.ends_on, days.end ].min
    last >= first ? Rational((last - first).to_i + 1, (days.end - days.begin).to_i + 1) : 0r
  end

  def line(budget_line, draws)
    amount = budget_line.revealed_amount
    approved = amount && Rational(amount.to_s) * PayBand::PER_YEAR.fetch(budget_line.period) * Rational(overlap(budget_line), TeamPlanning::Cost::YEAR_DAYS)
    funded = @drawn[budget_line.id].sort.to_h
    heads = heads_of(draws)
    head_count = head_count_of(budget_line)
    mismatched = approved ? funded.keys - [ budget_line.currency ] : []
    line = Line.new(line: budget_line, approved:, funded:, funded_heads: heads,
                    remaining: approved && mismatched.empty? ? approved - funded.fetch(budget_line.currency, 0r) : nil,
                    remaining_head_count: head_count && head_count - heads.fte, mismatched:, over: nil)
    line.with(over: over("line", approved: approved ? { budget_line.currency => approved } : {}, spent: funded,
                                 head_count:, fte: heads.fte))
  end

  # Spent is what the lines stating the limit draw, plus the unfunded part,
  # as nothing inside a cost centre or the organisation is outside its
  # budget. A line silent on money or heads is outside that limit. A
  # currency no line approves is mismatched, never judged.
  def over(scope, approved:, spent:, head_count:, fte:)
    return unless @strictness.fetch("scope") == scope

    strictness = TeamPlanning::RuleKinds::BudgetStrictness
    spent = spent.reject { |_, amount| amount.zero? }
    money = approved.select { |currency, amount| amount < spent.fetch(currency, 0r) }.keys.sort if strictness.money?(@strictness) && approved.any?
    heads = (head_count < fte if strictness.heads?(@strictness) && head_count)
    Over.new(money:, heads:, heads_by: (fte - head_count if heads), mismatched: approved.any? ? (spent.keys - approved.keys).sort : [])
  end

  # A line outside the period counts no heads over it, as it approves no money.
  def head_count_of(budget_line)
    budget_line.head_count && (overlap(budget_line).positive? ? Rational(budget_line.head_count.to_s) : 0r)
  end

  def heads_of(draws) = Heads.new(positions: draws.map { it.first.position.id }.uniq.size, fte: draws.sum(0r) { |funded, draw| funded.fte * draw.share })

  def overlap(budget_line)
    first = [ budget_line.starts_on, @period.begin ].max
    last = [ budget_line.ends_on, @period.end ].min
    last >= first ? (last - first).to_i + 1 : 0
  end

  def cost_centres(lines, funding, forecast)
    by_line = lines.group_by { it.line.cost_centre.presence }
    unfunded = with_added(@unfunded_by_cost_centre, @added)
    unfunded_heads = unfunded_heads_by(funding) { it.cost_centre.cost_centre }
    forecast_fte = forecast.rows.group_by(&:cost_centre).transform_values { |rows| rows.sum(0r, &:headcount) }
    keys = (by_line.keys | unfunded.keys | unfunded_heads.keys | @unbooked_by_cost_centre.keys).sort_by { [ it.nil? ? 1 : 0, it.to_s ] }
    keys.index_with do |cost_centre|
      lines = by_line.fetch(cost_centre, [])
      drawn = lines.flat_map { @by_line.fetch(it.line.id, []) }
      summed(lines, heads_of(drawn), unfunded.fetch(cost_centre, {}), unfunded_heads.fetch(cost_centre, NO_HEADS),
             unbooked: @unbooked_by_cost_centre.fetch(cost_centre, {}), forecast_fte: forecast_fte.fetch(cost_centre, 0r), scope: "cost_centre")
    end
  end

  def with_added(unfunded, added)
    (unfunded.keys | added.keys).to_h { [ it, add(unfunded.fetch(it, {}), added.fetch(it, {})) ] }
  end

  def units(funding)
    unit_of = ->(funded) { funded.position.unit_id if @live.include?(funded.position.unit_id) }
    funded_heads = Hash.new(NO_HEADS)
    funding.positions.each { funded_heads[unit_of.(it)] += Heads.new(positions: it.funded? ? 1 : 0, fte: it.funded_fte) }
    unfunded_heads = unfunded_heads_by(funding, &unit_of)
    unfunded = with_added(@unfunded_by_unit, @added_by_unit)
    keys = (funded_heads.keys | unfunded_heads.keys | @drawn_by_unit.keys | unfunded.keys | @unbooked_by_unit.keys).sort_by { [ it.nil? ? 1 : 0, it.to_s ] }
    keys.index_with do |unit_id|
      UnitTotals.new(funded: converted(@drawn_by_unit.fetch(unit_id, {})), funded_heads: funded_heads[unit_id],
                     unfunded: converted(unfunded.fetch(unit_id, {})), unfunded_heads: unfunded_heads.fetch(unit_id, NO_HEADS),
                     unbooked: converted(@unbooked_by_unit.fetch(unit_id, {})))
    end
  end

  def unfunded_heads_by(funding, &key)
    funding.positions.reject(&:funded?).group_by(&key).transform_values do |positions|
      Heads.new(positions: positions.size, fte: positions.sum(0r) { it.fte - it.funded_fte })
    end
  end

  def totals(lines, funding, forecast)
    unfunded = (@unfunded_by_cost_centre.values + @added.values).reduce({}) { |sum, money| add(sum, money) }
    summed(lines, Heads.new(positions: funding.funded.positions, fte: funding.funded.fte), unfunded,
           Heads.new(positions: funding.unfunded.positions, fte: funding.unfunded.fte),
           unbooked: @unbooked_by_cost_centre.values.reduce({}) { |sum, money| add(sum, money) },
           forecast_fte: forecast.rows.sum(0r, &:headcount), scope: "organisation")
  end

  def summed(lines, funded_heads, unfunded, unfunded_heads, unbooked:, forecast_fte:, scope:)
    priced = lines.select(&:approved)
    counted = lines.select { it.line.head_count }
    head_count = counted.sum(0r) { head_count_of(it.line) } if counted.any?
    approved = priced.group_by { it.line.currency }.transform_values { it.sum(0r, &:approved) }
    Totals.new(approved: converted(approved), head_count:, funded: converted(lines.map(&:funded).reduce({}) { |sum, money| add(sum, money) }), funded_heads:,
               remaining: converted(priced.select(&:remaining).group_by { it.line.currency }.transform_values { it.sum(0r, &:remaining) }),
               remaining_left_out: priced.reject(&:remaining).map { it.line.id },
               remaining_head_count: head_count && counted.sum(0r, &:remaining_head_count),
               unfunded: converted(unfunded), unfunded_heads:, unbooked: converted(unbooked),
               over: over(scope, approved:, spent: add(priced.map(&:funded).reduce({}) { |sum, money| add(sum, money) }, unfunded),
                                 head_count:, fte: counted.sum(0r) { it.funded_heads.fte } + unfunded_heads.fte + forecast_fte))
  end

  def unpriced(seats)
    seats.select { it.position_id && !priced?(it) }.group_by(&:position_id).sort.map do |position_id, group|
      draws = @funded[position_id]&.draws.to_a.select(&:held)
      Unpriced.new(position_id:, unit_id: group.first.unit_id, reasons: group.map(&:reason).uniq.sort, budget_line_ids: draws.map(&:budget_line_id))
    end
  end

  # A refused on-cost leaves the base priced, so base_only still counts it.
  def priced?(seat) = !seat.unpriced? || (!@inclusive && !seat.base.nil?)

  def add(one, other) = one.merge(other) { |_, a, b| a + b }

  def converted(native)
    native = native.reject { |_, amount| amount.zero? }.sort.to_h
    return TeamPlanning::Cost::Sum.new(native:, converted: nil, missing: [ TeamPlanning::Cost::NO_REFERENCE ]) unless @reference

    factors = native.keys.index_with { factor(it) }
    missing = factors.values.grep(String)
    return TeamPlanning::Cost::Sum.new(native:, converted: nil, missing:) if missing.any?

    TeamPlanning::Cost::Sum.new(native:, converted: native.sum(0r) { |currency, amount| amount * factors[currency] }, missing: [])
  end

  def factor(currency)
    @factors[currency] ||= @inputs.factor(from: currency, to: @reference, on: @period.begin)
  rescue ExchangeRate::MissingRate => e
    @factors[currency] = e.message
  end
end
