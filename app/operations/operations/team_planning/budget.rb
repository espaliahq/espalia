# frozen_string_literal: true

# A scenario's four budget numbers, through {TeamPlanning::Budget}
# ([#369](https://github.com/espaliahq/espalia/issues/369)). Funded and
# unfunded price seats as team_planning_cost does for the same caller, and a
# member without the see-pay right gets no money at all, as a budget line's
# amount is pay ([#367](https://github.com/espaliahq/espalia/issues/367)). It names no person, but its money follows the
# people in each position, so the forgotten-person audit walks it.
class Operations::TeamPlanning::Budget < Operations::Base
  include Operations::TeamPlanning::PlanRead
  include Operations::TeamPlanning::BudgetFigures

  description "Get the four budget numbers for a scenario of a Team Planning plan the caller is in: approved, " \
              "funded, remaining and unfunded. basis is the budget_basis rule: inclusive (base pay plus on-cost, the " \
              "default) or base_only, and every money figure is on it. Approved is each budget line's amount, made " \
              "yearly, over the days its period overlaps the scenario's out of 365, in its own currency, beside its " \
              "head_count; a line with no amount approves null, never zero. Funded is what the seats team_planning_cost " \
              "prices for this caller cost, each at the share its position draws on a line (as team_planning_funding " \
              "derives or sets it), for the days of the seat the line's period covers, so it follows pay_view. Unfunded is " \
              "the rest: the share and days no held draw funds, seats in no position, and forecast rows that add money, " \
              "which count as their kind prices them; forecast is their sum. A forecast saving is booked on seats, so it " \
              "lowers funded or unfunded and never makes either negative: a hiring lag shrinks its own open seat, which " \
              "draws only from the day it fills, and attrition spreads over the filled, priced seats of its unit whose " \
              "holders sit in its cost centre and currency, in proportion to their money, each taking at most what it " \
              "costs. unbooked is the FORECAST saving no seat could take, zero or less, never inside unfunded or counted " \
              "as spent; a screen labels it 'Forecast saving with no seat to take it from'. On an inclusive basis, funded " \
              "plus unfunded plus unbooked is team_planning_cost's scenario total, per currency. On base_only, a forecast " \
              "row is weighed in each currency on the base it gives there, and a hiring lag on each part's own. A seat " \
              "takes a saving scaled to its base, and what no seat takes is unbooked at that base. So when every row and " \
              "part gives a base in a currency, the three add up there to base pay plus the forecast's base share. A row " \
              "or part with no base in a currency is weighed there with on-cost. A seat still books its saving at the " \
              "seat's own base share. Only what such a row adds, and what no seat takes of its saving, counts whole, " \
              "on-cost included, and sets forecast_on_cost true. forecast_on_cost is null without see-pay. Remaining is approved less funded in the line's own currency, and " \
              "head_count less the FTE drawn. Money stays per currency: a line drawn on in another currency lists it in " \
              "mismatched_currencies, never converted, and its remaining amount is null, as approved less only the part in " \
              "its own currency would overstate it; a remaining total leaves such lines out and lists their ids under " \
              "remaining.left_out.mismatched_currencies, so a total with any listed is not complete. Only the scenario-wide total and forecast carry `converted` and `missing`, in the " \
              "reference currency at the period's start; every group sum is `native` alone. cost_centres (by the cost " \
              "centre a line was approved for, null for none; unfunded money by the seat's cost centre, unfunded head " \
              "count by the position's) carry all four and unbooked; budget_lines carry approved, funded and remaining; units carry " \
              "funded, unfunded and unbooked. Head counts are positions and FTE: a line or cost centre counts " \
              "each position drawing on it once, at the FTE it draws, while units and the total count the positions " \
              "funded whole, as team_planning_funding does, so funded and unfunded add up to every position. A position with a seat no pay band prices still counts in head count and is listed under " \
              "unpriced with no money; so is one whose on-cost is refused, unless the basis is base_only, which funds its base. Figures are decimal strings. The baseline has no period, so it can't be the " \
              "scenario. strictness is the budget_strictness rule, with the preset it equals or null, and its scope " \
              "decides where the budget is held: each budget line, each cost centre or the total (organisation) carries " \
              "over, and the rest carry null. over.money lists the currencies it spends more of than its lines approve " \
              "(null when the limit is heads or no line approves an amount); over.heads says whether it holds more FTE " \
              "than its lines count (null when the limit is money or no line states a head count). A cost centre or the " \
              "total spends its unfunded money and heads too. Nothing is converted to judge it: a currency no line " \
              "approves goes in over.mismatched_currencies, never counted. A budget line's amount is pay: money is false for a " \
              "caller without the plan's see-pay right, who gets every head count and no money, so every amount, currency, " \
              "native, converted and missing (unbooked's among them) is null, over.money is null and nothing is mismatched. #{PRICED_AS_ARCHIVED} #{OPEN_ENDED} Refused, as an unknown plan, unless the caller is a member."
  category :read
  approval :none

  parameter :plan_id, String, required: true
  parameter :scenario_id, String, required: true, schema: { description: "A scenario of the plan; not the plan's id, as the baseline has no period." }

  # @return [Hash] `{ plan_id, scenario_id, basis, strictness, period, pay_view, money, reference_currency, total, forecast, forecast_on_cost,
  #   budget_lines, cost_centres, units, unpriced }`
  def perform
    plan = plan!
    scenario_id = scenario_id!(:scenario_id)
    report = refusing_bad_plans { ::TeamPlanning::Budget.new(context:, plan:, scenario_id:).call }
    @money = report.money
    { plan_id: plan.id, **priced_as_archived(plan), scenario_id:, basis: report.basis, strictness: ::TeamPlanning::RuleKinds::BudgetStrictness.describe(report.strictness), period: period(report), pay_view: report.pay_view,
      money: report.money, reference_currency: report.reference_currency, total: totals(report.totals), forecast: money(report.forecast),
      forecast_on_cost: report.forecast_on_cost,
      budget_lines: report.lines.map { line(it) },
      cost_centres: report.cost_centres.map { |cost_centre, totals| { cost_centre:, **totals(totals, money: method(:native_money)) } },
      units: report.units.map { |unit_id, totals| { unit_id:, **unit(totals) } },
      unpriced: report.unpriced.map(&:to_h) }
  end

  private

  def line(line)
    budget_line = line.line
    { budget_line_id: budget_line.id, cost_centre: budget_line.cost_centre.presence, currency: (budget_line.currency if @money),
      approved: { amount: figure(line.approved), head_count: figure(budget_line.head_count) },
      funded: { native: line.funded&.transform_values { decimal(it) }, **heads(line.funded_heads) },
      remaining: { amount: figure(line.remaining), head_count: figure(line.remaining_head_count) },
      mismatched_currencies: line.mismatched, over: over(line.over) }
  end

  def unit(totals)
    { funded: { **native_money(totals.funded), **heads(totals.funded_heads) }, unfunded: { **native_money(totals.unfunded), **heads(totals.unfunded_heads) },
      unbooked: native_money(totals.unbooked) }
  end
end
