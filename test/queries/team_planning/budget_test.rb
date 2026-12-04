# frozen_string_literal: true

require "test_helper"

class TeamPlanning::BudgetTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2025-12-01" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM
  YEAR = { starts_on: "2026-01-01", ends_on: "2026-12-31", origin: "new" }.freeze

  class Hiring < TeamPlanning::ForecastKind
    def self.rule_name = "test_budget_hiring"
    def self.description = "What each unit's forecast hires cost"
    def self.default = { "per_unit" => "0" }

    def self.forecast(frame)
      frame.map.units.map { frame.row(unit_id: it.id, cost_centre: "CC-F", headcount: 1r, cost: { "EUR" => Rational(frame.rule_at(it.id)["per_unit"]) }) }
    end

    def self.json_schema = { type: "object", properties: { per_unit: { type: "string" } }, required: %w[per_unit], additionalProperties: false }

    def self.check(value) = value
  end

  class Saving < TeamPlanning::ForecastKind
    def self.rule_name = "test_budget_saving"
    def self.description = "What each unit's forecast leavers save"
    def self.default = { "amount" => "0", "cost_centre" => "Platform" }

    def self.forecast(frame)
      frame.map.units.filter_map do |unit|
        rule = frame.rule_at(unit.id)
        saving = Rational(rule["amount"])
        frame.row(unit_id: unit.id, cost_centre: rule["cost_centre"], headcount: 0r, cost: { "EUR" => -saving }) if saving.positive?
      end
    end

    def self.json_schema
      { type: "object", properties: { amount: { type: "string" }, cost_centre: { type: "string" } }, required: %w[amount cost_centre], additionalProperties: false }
    end

    def self.check(value) = value
  end

  class SavingWithEmptyBase < Saving
    def self.rule_name = "test_budget_saving_empty_base"

    def self.forecast(frame) = super.map { it.with(base: {}) }
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    people = OrgGraph::CommandHandler.new(actor: SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    departments, teams = Array.new(2) { SecureRandom.uuid_v7 }
    @engineering, @payments = Array.new(2) { SecureRandom.uuid_v7 }

    travel_to Time.utc(2025, 12, 15, 9)
    as_tenant do
      @engineer = create(:framework_role, code: "E", name: "Software Engineer")
      @e5 = create(:framework_level, role_id: @engineer.role_id, ordinal: 5, title: "Senior SWE")
      @e6 = create(:framework_level, role_id: @engineer.role_id, ordinal: 6, title: "Staff SWE")

      structure.define_taxonomy([ { level_id: departments, name: "Department" }, { level_id: teams, name: "Team" } ], effective_on: "2025-01-01")
      structure.create_unit(@engineering, "Engineering", level_id: departments, effective_on: "2025-01-01")
      structure.create_unit(@payments, "Payments", level_id: teams, parent_id: @engineering, effective_on: "2025-01-01")

      @ada, @brook = %w[Ada Brook].map { create(:person, tenant: @tenant, name: "#{it} Quill") }
      people.record_person(@ada.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0,
                                               country: "Mu", cost_centre: "CC-1")
      people.record_person(@brook.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0,
                                                 country: "Atlantis", cost_centre: "Platform")
      people.set_membership(@ada.id, @engineering, **ESPALIA, allocation: 1.0)
      people.set_membership(@brook.id, @payments, **ESPALIA, allocation: 1.0)

      ReferenceCurrency.create!(currency: "EUR")
      add_pay_band!(level: @e5, currency: "EUR", period: "year", minimum: 0, midpoint: 100_000, maximum: 200_000)

      @planner = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @plan_id = SecureRandom.uuid_v7
      TeamPlanning::CommandHandler.new(actor: context_for(@planner)).create_plan(@plan_id, name: "Next year", base_on: Date.new(2026, 1, 1))
    end
    @year = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, relation: "then", name: "2026", ends_on: "2026-12-31")[:scenario_id]
    # These price open seats from the day they open; the hiring lag has its own tests.
    operation(Operations::TeamPlanning::SetRule, scenario_id: @plan_id, rule: "time_to_hire", value: { days: "0" })
  end

  def as_tenant(tenant = @tenant, &) = ActsAsTenant.with_tenant(tenant, &)

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def operation(operation, scenario_id: @year, **params)
    as_tenant { operation.call(context: context_for(@planner), params: { plan_id: @plan_id, scenario_id:, **params }.compact) }
  end

  def open_position(level: @e5, unit_id: @payments, fte: 1, cost_centre: "Platform")
    operation(Operations::TeamPlanning::SetPosition, role_id: level.role_id, level_id: level.level_id, unit_id:, fte:, basis: "new", target_start: "2026-01-01", cost_centre:)[:position_id]
  end

  def line(**attributes) = as_tenant { BudgetLine.create!(**YEAR, **attributes).id }

  def euros(amount, **attributes) = line(amount:, currency: "EUR", period: "year", **attributes)

  def fill(position_id, person) = operation(Operations::TeamPlanning::SetAssignment, person_id: person.id, placements: [ { position_id:, allocation: 1 } ])

  def budget
    as_tenant { TeamPlanning::Budget.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year).call }
  end

  def budget_as(context)
    as_tenant { TeamPlanning::Budget.new(context:, plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year).call }
  end

  def cost
    as_tenant { TeamPlanning::Cost.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year).call }
  end

  def of(report, line_id) = report.lines.find { it.line.id == line_id }

  def with_kinds(*kinds)
    kinds.each { TeamPlanning::RuleKinds.register(it) }
    yield
  ensure
    kinds.each { TeamPlanning::RuleKinds.unregister(it) }
  end

  def save(amount, cost_centre: "Platform")
    operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "test_budget_saving", value: { amount: amount.to_s, cost_centre: })
  end

  # Unfunded is never negative and unbooked never positive, anywhere; and on an
  # inclusive basis funded, unfunded and unbooked add up to the cost read's total.
  def assert_books(report)
    [ report.totals, *report.cost_centres.values, *report.units.values ].each do |totals|
      assert(totals.unfunded.native.values.none?(&:negative?), "unfunded #{totals.unfunded.native}")
      assert(totals.unbooked.native.values.none?(&:positive?), "unbooked #{totals.unbooked.native}")
    end
    return unless report.basis == "inclusive"

    totals = report.totals
    assert_equal plus(cost.parts.total.native), plus(totals.funded.native, totals.unfunded.native, totals.unbooked.native)
  end

  def plus(*natives) = natives.reduce({}) { |sum, native| sum.merge(native) { |_, a, b| a + b } }.reject { |_, amount| amount.zero? }.sort.to_h

  should "approve a line's amount over the days its period overlaps the scenario's, and a head count line no money" do
    yearly = euros(120_000, cost_centre: "Platform")
    monthly = line(amount: 1000, currency: "USD", period: "month", starts_on: "2026-07-01")
    counted = line(head_count: 2)
    report = budget

    assert_equal 120_000r, of(report, yearly).approved
    assert_equal 12_000r * Rational(184, 365), of(report, monthly).approved, "July to December is 184 days"
    assert_equal [ nil, nil, 2r ], [ of(report, counted).approved, of(report, counted).remaining, of(report, counted).remaining_head_count ]
    assert_equal({ "EUR" => 120_000r, "USD" => 12_000r * Rational(184, 365) }, report.totals.approved.native)
    assert_equal 2r, report.totals.head_count
  end

  should "fund each line with what its positions cost, at each draw's share, and leave the rest remaining" do
    platform = euros(250_000, cost_centre: "Platform", head_count: 3)
    open_position
    open_position(fte: 0.5)
    funded = of(budget, platform)

    assert_equal [ { "EUR" => 150_000r }, 100_000r ], [ funded.funded, funded.remaining ]
    assert_equal [ 2, 1.5r, 1.5r ], [ funded.funded_heads.positions, funded.funded_heads.fte, funded.remaining_head_count ]
    assert_equal({ "EUR" => 100_000r }, budget.cost_centres["Platform"].remaining.native)
  end

  should "fund only the days a line's period covers, and leave the rest unfunded" do
    second_half = euros(100_000, cost_centre: "Platform", starts_on: "2026-07-01")
    open_position
    report = budget
    covered = 100_000r * Rational(184, 365)

    assert_equal({ "EUR" => covered }, of(report, second_half).funded)
    assert_equal({ "EUR" => 300_000r - covered }, report.totals.unfunded.native, "January to June, plus Ada and Brook")
  end

  should "split a position's money across the lines it draws on" do
    one = euros(100_000, cost_centre: "Platform")
    other = euros(100_000, cost_centre: "Platform", role_id: @engineer.role_id)
    seat = open_position
    operation(Operations::TeamPlanning::SetPositionFunding, position_id: seat,
                                                            draws: [ { budget_line_id: one, share: "0.25" }, { budget_line_id: other, share: "0.75" } ])
    report = budget

    assert_equal [ { "EUR" => 25_000r }, { "EUR" => 75_000r } ], [ of(report, one).funded, of(report, other).funded ]
    assert_equal({ "EUR" => 100_000r }, report.totals.funded.native)
    assert_equal({ "EUR" => 200_000r }, report.totals.unfunded.native, "Ada and Brook hold no position")
  end

  should "measure funded on the basis the budget_basis rule names" do
    platform = euros(200_000, cost_centre: "Platform")
    open_position
    operation(Operations::TeamPlanning::SetRule, unit_id: @engineering, rule: "on_cost", value: { model: "flat", params: { percent: "10" } })

    assert_equal [ "inclusive", { "EUR" => 110_000r } ], budget.then { [ it.basis, of(it, platform).funded ] }

    operation(Operations::TeamPlanning::SetRule, rule: "budget_basis", value: { basis: "base_only" })

    assert_equal [ "base_only", { "EUR" => 100_000r } ], budget.then { [ it.basis, of(it, platform).funded ] }
  end

  should "add funded and unfunded up to the cost read's total, per currency, with every unit and cost centre agreeing" do
    with_kinds(Hiring) do
      platform = euros(150_000, cost_centre: "Platform")
      filled = open_position
      fill(filled, @brook)
      open_position(cost_centre: "Elsewhere")
      gone = euros(10_000, cost_centre: "Gone")
      split = open_position(fte: 0.5)
      operation(Operations::TeamPlanning::SetPositionFunding, position_id: split, draws: [ { budget_line_id: platform, share: "0.5" },
                                                                                            { budget_line_id: gone, share: "0.5" } ])
      operation(Operations::TeamPlanning::CutBudgetLine, budget_line_id: gone)
      operation(Operations::TeamPlanning::SetRule, rule: "test_budget_hiring", value: { per_unit: "1000" })
      report = budget
      totals = report.totals

      assert_equal cost.parts.total.native, plus(totals.funded.native, totals.unfunded.native)
      assert_equal({ "EUR" => 2000r }, report.forecast.native)
      assert_equal totals.unfunded.native, plus(*report.cost_centres.values.map { it.unfunded.native })
      assert_equal totals.unfunded.native, plus(*report.units.values.map { it.unfunded.native })
      assert_equal totals.funded.native, plus(*report.units.values.map { it.funded.native })
      assert_equal [ 1, 0.25r ], [ totals.funded_heads.positions, totals.funded_heads.fte - 1 ], "the filled seat whole, and a quarter of the split"
    end
  end

  should "flag a line drawn on in another currency, give it no remaining, and name it as left out of the remaining totals" do
    dollars = line(amount: 150_000, currency: "USD", period: "year", cost_centre: "Platform")
    open_position
    report = budget

    assert_equal [ { "EUR" => 100_000r }, [ "EUR" ], nil ], of(report, dollars).then { [ it.funded, it.mismatched, it.remaining ] }
    assert_equal [ {}, [ dollars ] ], report.totals.then { [ it.remaining.native, it.remaining_left_out ] }
    assert_equal [ dollars ], report.cost_centres.fetch("Platform").remaining_left_out
    assert_nil report.totals.approved.converted, "no USD rate, so the grand total doesn't convert"
    assert_not_empty report.totals.approved.missing
  end

  def strictness(**value) = operation(Operations::TeamPlanning::SetRule, rule: "budget_strictness", value:)

  should "hold each line under position control, and judge nothing above it" do
    platform = euros(150_000, cost_centre: "Platform", head_count: 1)
    open_position
    open_position
    report = budget

    assert_equal "position_control", TeamPlanning::RuleKinds::BudgetStrictness.preset_of(report.strictness)
    assert_equal TeamPlanning::Budget::Over.new(money: [ "EUR" ], heads: true, heads_by: 1r, mismatched: []), of(report, platform).over
    assert_nil report.cost_centres["Platform"].over
    assert_nil report.totals.over
  end

  should "move only where over is judged, leaving the four numbers as they were" do
    euros(150_000, cost_centre: "Platform", head_count: 1)
    open_position
    numbers = ->(totals) { totals.to_h.except(:over) }
    before = budget

    strictness(preset: "cost_centre")
    after = budget

    assert_equal before.lines.map { it.to_h.except(:over) }, after.lines.map { it.to_h.except(:over) }
    assert_equal before.cost_centres.transform_values(&numbers), after.cost_centres.transform_values(&numbers)
    assert_equal numbers.(before.totals), numbers.(after.totals)
    assert_equal [ nil, false ], [ after.lines.sole.over, after.cost_centres["Platform"].over.heads ]
  end

  should "judge over per currency without converting, under a cost centre's or the organisation's limit" do
    euro = euros(150_000, cost_centre: "Platform")
    dollar = line(amount: 1_000_000, currency: "USD", period: "year", cost_centre: "Platform")
    as_tenant { ExchangeRate.create!(from_currency: "USD", to_currency: "EUR", rate: 1, applies_from: Date.new(2025, 1, 1)) }
    2.times { operation(Operations::TeamPlanning::SetPositionFunding, position_id: open_position, draws: [ { budget_line_id: euro } ]) }
    strictness(preset: "cost_centre")
    report = budget

    assert_equal TeamPlanning::Budget::Over.new(money: [ "EUR" ], heads: nil, mismatched: []), report.cost_centres["Platform"].over,
                 "the dollars left over don't cover the euros spent"
    assert_predicate report.cost_centres["Platform"].remaining.converted, :positive?, "converted, it would read as under"
    assert_equal [ nil, nil, nil ], [ of(report, euro).over, of(report, dollar).over, report.totals.over ]

    strictness(preset: "envelope")
    report = budget

    assert_equal TeamPlanning::Budget::Over.new(money: [ "EUR" ], heads: nil, mismatched: []), report.totals.over, "an envelope holds money, not heads"
    assert_nil report.cost_centres["Platform"].over
  end

  # A budget amount is pay ([#367](https://github.com/espaliahq/espalia/issues/367)).
  context "read by a member without the see-pay right" do
    setup do
      viewer = as_tenant { create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant)) }
      operation(Operations::TeamPlanning::AddPlanMember, scenario_id: nil, person_id: viewer.person_id, role: "viewer")
      @viewer = context_for(viewer)
    end

    should "keep every head count and drop every money figure" do
      platform = euros(150_000, cost_centre: "Platform", head_count: 1)
      dollars = line(amount: 1000, currency: "USD", period: "year", cost_centre: "Platform")
      2.times { open_position }
      held = budget
      report = budget_as(@viewer)

      assert_equal [ true, false ], [ held.money, report.money ]
      assert_equal [ nil, nil, nil ], of(report, platform).then { [ it.approved, it.funded, it.remaining ] }
      assert_equal of(held, platform).remaining_head_count, of(report, platform).remaining_head_count
      assert_equal of(held, platform).over.with(money: nil, mismatched: []), of(report, platform).over
      assert_equal [ [], nil ], of(report, dollars).then { [ it.mismatched, it.over&.money ] }
      assert_equal [ nil, nil, nil, nil, [] ], report.totals.then { [ it.approved, it.funded, it.remaining, it.unfunded, it.remaining_left_out ] }
      assert_equal held.totals.head_count, report.totals.head_count
      assert_nil report.forecast
      assert(report.units.values.all? { it.funded.nil? && it.unfunded.nil? })
    end

    should "judge a line over on money alone as not over" do
      platform = euros(50_000, cost_centre: "Platform")
      open_position

      assert_equal [ "EUR" ], of(budget, platform).over.money
      assert_equal TeamPlanning::Budget::Over.new(money: nil, heads: nil, heads_by: nil, mismatched: []), of(budget_as(@viewer), platform).over
    end
  end

  should "spend a cost centre's unfunded money against its budget, and hold no money where no line approves any" do
    platform = euros(150_000, cost_centre: "Platform")
    line(head_count: 1, cost_centre: "Elsewhere")
    open_position
    open_position(cost_centre: "Elsewhere")
    strictness(preset: "cost_centre")
    report = budget

    assert_equal 50_000r, of(report, platform).remaining
    assert_equal [ "EUR" ], report.cost_centres["Platform"].over.money, "Brook holds no position, and is paid from Platform all the same"
    assert_equal TeamPlanning::Budget::Over.new(money: nil, heads: false, mismatched: []), report.cost_centres["Elsewhere"].over
  end

  should "count no heads on a line outside the scenario's period, while its draws still spend" do
    line(head_count: 1, cost_centre: "Platform")
    later = line(head_count: 100, cost_centre: "Platform", starts_on: "2027-01-01", ends_on: "2027-12-31")
    open_position
    operation(Operations::TeamPlanning::SetPositionFunding, position_id: open_position, draws: [ { budget_line_id: later } ])
    strictness(preset: "cost_centre")
    report = budget

    assert_equal [ 1r, 1r ], [ report.cost_centres["Platform"].head_count, report.totals.head_count ]
    assert report.cost_centres["Platform"].over.heads, "next year's hundred heads don't cover this year's two"

    strictness(preset: "position_control")

    assert_equal [ -1r, true ], [ of(budget, later).remaining_head_count, of(budget, later).over.heads ]
  end

  should "spend a forecast's headcount against a cost centre's and the organisation's head count" do
    with_kinds(Hiring) do
      line(head_count: 1, cost_centre: "CC-F")
      operation(Operations::TeamPlanning::SetRule, rule: "test_budget_hiring", value: { per_unit: "1000" })
      strictness(preset: "cost_centre")

      assert budget.cost_centres["CC-F"].over.heads, "a hire forecast in each of the two units takes two heads"

      strictness(match: [], limit: "heads", scope: "organisation")

      assert budget.totals.over.heads
    end
  end

  should "count a blank cost centre's unfunded money as no cost centre's" do
    before = budget.cost_centres
    as_tenant do
      OrgGraph::CommandHandler.new(actor: SYSTEM).change_cost_centre(@brook.id, "", **ESPALIA)
    end
    after = budget.cost_centres

    assert_equal [ "CC-1", "Platform" ], before.keys
    assert_equal [ "CC-1", nil ], after.keys, "a blank cost centre is none, not a cost centre of its own"
    assert_equal before["Platform"].unfunded.native, after[nil].unfunded.native
  end

  should "hold a cost centre only on the lines that state each limit" do
    money = euros(150_000, cost_centre: "Data")
    heads = line(head_count: 2, cost_centre: "Data")
    fund = ->(budget_line_id) { operation(Operations::TeamPlanning::SetPositionFunding, position_id: open_position(cost_centre: "Data"), draws: [ { budget_line_id: } ]) }
    fund.(money)
    2.times { fund.(heads) }
    strictness(preset: "cost_centre")

    assert_equal TeamPlanning::Budget::Over.new(money: [], heads: false, mismatched: []), budget.cost_centres["Data"].over,
                 "the head count line's seats spend no approved money, and the money line's seat takes no counted head"
  end

  should "flag a line drawn on in another currency, never judging it on that money" do
    dollars = line(amount: 50_000, currency: "USD", period: "year", cost_centre: "Platform")
    open_position

    assert_equal TeamPlanning::Budget::Over.new(money: [], heads: nil, mismatched: [ "EUR" ]), of(budget, dollars).over,
                 "100,000 euros against 50,000 dollars is neither over nor under"
  end

  should "not flag a line as drawn on in another currency for a draw on days its period misses" do
    dollars = line(amount: 150_000, currency: "USD", period: "year", cost_centre: "Platform", starts_on: "2027-01-01", ends_on: "2027-12-31")
    seat = open_position(cost_centre: "Elsewhere")
    operation(Operations::TeamPlanning::SetPositionFunding, position_id: seat, draws: [ { budget_line_id: dollars, share: "1" } ])
    report = budget

    assert_equal [ {}, [], 0r ], of(report, dollars).then { [ it.funded, it.mismatched, it.remaining ] }
    assert_empty report.totals.remaining_left_out
  end

  should "count a position no band prices in head count, under unpriced with no money" do
    platform = line(head_count: 2, cost_centre: "Platform")
    staff = open_position(level: @e6)
    report = budget

    assert_equal [ 1, {} ], [ of(report, platform).funded_heads.positions, of(report, platform).funded ]
    assert_equal 1r, of(report, platform).remaining_head_count
    assert_equal [ [ staff, [ "no_band" ], [ platform ] ] ], report.unpriced.map { [ it.position_id, it.reasons, it.budget_line_ids ] }
  end

  should "fund a seat whose on-cost is refused on its base under base_only, and list it as unpriced when inclusive" do
    as_tenant { add_pay_band!(level: @e6, currency: "USD", period: "year", minimum: 0, midpoint: 150_000, maximum: 200_000) }
    platform = line(amount: 200_000, currency: "USD", period: "year", cost_centre: "Platform")
    staff = open_position(level: @e6)
    laptop = { model: "itemised", params: { items: [ { name: "Laptop", amount: "2000", currency: "EUR" } ] } }
    operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "on_cost", value: laptop)

    assert_equal [ {}, [ [ staff, [ "on_cost_refused" ] ] ] ], budget.then { [ of(it, platform).funded, it.unpriced.map { |seat| [ seat.position_id, seat.reasons ] } ] }

    operation(Operations::TeamPlanning::SetRule, rule: "budget_basis", value: { basis: "base_only" })

    assert_equal [ { "USD" => 150_000r }, [] ], budget.then { [ of(it, platform).funded, it.unpriced ] }
  end

  def shared(scenario_id = @year, as: @planner)
    as_tenant do
      context = context_for(as)
      plan = TeamPlanningPlan.find(@plan_id)
      TeamPlanning::Resolution.new(context:, plan:, scenario_id:).shared(TeamPlanning::Repository.new.load_plan(@plan_id)).first
    end
  end

  should "read the same funding, cost and budget from a scenario its caller already resolved" do
    euros(250_000, cost_centre: "Platform", head_count: 3)
    line(head_count: 1, cost_centre: "CC-1")
    fill(open_position, @ada)
    open_position(fte: 0.5, cost_centre: nil)
    resolved = shared
    as_tenant do
      context = context_for(@planner)
      plan = TeamPlanningPlan.find(@plan_id)
      aggregate = TeamPlanning::Repository.new.load_plan(@plan_id)
      read = ->(query, **given) { query.new(context:, plan:, scenario_id: @year, aggregate:, **given) }

      assert_equal read.(TeamPlanning::Funding).call, read.(TeamPlanning::Funding, shared: resolved).call
      alone = read.(TeamPlanning::Cost).call(at_end: false)
      assert_equal alone, read.(TeamPlanning::Cost, shared: resolved).call(at_end: false)
      unpriced = read.(TeamPlanning::Cost, shared: resolved).call(at_end: false, baseline: false)
      assert_equal alone.with(baseline: nil), unpriced
      assert_raises(ArgumentError) { unpriced.parts }
      assert_equal read.(TeamPlanning::Budget).call, read.(TeamPlanning::Budget, shared: resolved).call
      assert_equal budget, read.(TeamPlanning::Budget).call
    end
  end

  should "refuse a scenario resolved for another viewer or scenario" do
    colleague = as_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    operation(Operations::TeamPlanning::AddPlanMember, scenario_id: nil, person_id: colleague.person_id, role: "viewer")
    other_viewer = shared(as: colleague)
    other_scenario = shared(@plan_id)
    as_tenant do
      plan = TeamPlanningPlan.find(@plan_id)
      [ TeamPlanning::Funding, TeamPlanning::Cost, TeamPlanning::Budget ].product([ other_viewer, other_scenario ]).each do |query, resolved|
        error = assert_raises(ArgumentError, query.name) { query.new(context: context_for(@planner), plan:, scenario_id: @year, shared: resolved) }
        assert_match "another viewer, plan or scenario", error.message
      end
    end
  end

  def priced(scenario_id = @year, as: @planner)
    as_tenant do
      TeamPlanning::Cost.new(context: context_for(as), plan: TeamPlanningPlan.find(@plan_id), scenario_id:).call(at_end: false, baseline: false)
    end
  end

  def budget_with(cost, as: @planner)
    as_tenant { TeamPlanning::Budget.new(context: context_for(as), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year, cost:).call }
  end

  should "give the same budget from a cost its caller already priced, with a mismatched currency and a line outside the period" do
    dollars = line(amount: 150_000, currency: "USD", period: "year", cost_centre: "Platform")
    later = line(head_count: 100, cost_centre: "Platform", starts_on: "2027-01-01", ends_on: "2027-12-31")
    euros(250_000, cost_centre: "CC-1", head_count: 3)
    fill(open_position(cost_centre: "CC-1"), @ada)
    operation(Operations::TeamPlanning::SetPositionFunding, position_id: open_position, draws: [ { budget_line_id: later } ])
    operation(Operations::TeamPlanning::SetPositionFunding, position_id: open_position, draws: [ { budget_line_id: dollars } ])
    strictness(preset: "cost_centre")
    alone = budget
    given = budget_with(priced)

    assert_equal alone, given
    assert_equal [ alone.totals, alone.lines, alone.cost_centres ], [ given.totals, given.lines, given.cost_centres ]
    assert_equal [ [ dollars ], [ "EUR" ] ], [ alone.totals.remaining_left_out, of(alone, dollars).mismatched ]
    assert_equal(-1r, of(alone, later).remaining_head_count, "the line outside the period counts no heads, while its draw still spends")
  end

  should "refuse a cost priced for another member or another scenario" do
    colleague = as_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    operation(Operations::TeamPlanning::AddPlanMember, scenario_id: nil, person_id: colleague.person_id, role: "viewer")
    as_tenant do
      plan = TeamPlanningPlan.find(@plan_id)
      [ priced(as: colleague), priced(@plan_id) ].each do |cost|
        error = assert_raises(ArgumentError) { TeamPlanning::Budget.new(context: context_for(@planner), plan:, scenario_id: @year, cost:) }
        assert_match "another viewer, plan or scenario", error.message
      end
    end
  end

  should "refuse a cost priced for a see-pay holder handed to the budget of a member without the right" do
    viewer = as_tenant { create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant)) }
    operation(Operations::TeamPlanning::AddPlanMember, scenario_id: nil, person_id: viewer.person_id, role: "viewer")
    held = priced

    assert_equal [ "band_ranges", "band_midpoints" ], [ held.pay_view, priced(as: viewer).pay_view ]
    error = assert_raises(ArgumentError) { budget_with(held, as: viewer) }
    assert_match "another viewer, plan or scenario", error.message
    assert_equal budget_as(context_for(viewer)), budget_with(priced(as: viewer), as: viewer)
  end

  should "refuse the baseline, which has no period" do
    error = assert_raises(TeamPlanning::Error) do
      as_tenant { TeamPlanning::Budget.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @plan_id).call }
    end
    assert_match "no period", error.message
  end

  should "take nothing from a seat with nothing left, dividing by nothing" do
    seat = Struct.new(:amount, :base, :held).new(0r, 0r, nil)

    assert_equal [ 0r, 0r ], [ false, true ].map { TeamPlanning::Budget::Booked.new(seat, true).take(100r, base: it) }
  end

  context "with a forecast saving" do
    setup do
      as_tenant do
        @cy = create(:person, tenant: @tenant, name: "Cy Quill")
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        people.record_person(@cy.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 0.5,
                                                country: "Atlantis", cost_centre: "Platform")
        people.set_membership(@cy.id, @payments, **ESPALIA, allocation: 1.0)
      end
      @platform = euros(100_000, cost_centre: "Platform")
      @brooks = open_position
      fill(@brooks, @brook)
    end

    should "spread a saving over the filled seats of its unit and cost centre, in proportion to their money" do
      with_kinds(Saving) do
        save(30_000)
        report = budget

        assert_equal({ "EUR" => 80_000r }, of(report, @platform).funded, "Brook's 100,000 takes two thirds")
        assert_equal({ "EUR" => 140_000r }, plus(report.totals.unfunded.native), "Ada's 100,000, and Cy's 50,000 less a third")
        assert_empty plus(report.totals.unbooked.native)
        assert_equal({ "EUR" => 20_000r }, plus(report.cost_centres["Platform"].remaining.native))
        assert_books report
      end
    end

    should "take no seat past what it costs, and report what none could take as unbooked" do
      with_kinds(Saving) do
        save(180_000)
        report = budget

        assert_empty plus(of(report, @platform).funded)
        assert_equal({ "EUR" => 100_000r }, plus(report.totals.unfunded.native), "Ada alone, in CC-1")
        assert_equal [ { "EUR" => -30_000r } ] * 3, [ report.totals, report.cost_centres["Platform"], report.units[@payments] ].map { plus(it.unbooked.native) }
        assert_books report
      end
    end

    should "report a saving with no seat in its cost centre as unbooked, whole" do
      with_kinds(Saving) do
        save(5000, cost_centre: "Nowhere")
        report = budget

        assert_equal({ "EUR" => -5000r }, plus(report.cost_centres["Nowhere"].unbooked.native))
        assert_equal [ {}, {} ], [ plus(report.cost_centres["Nowhere"].unfunded.native), plus(report.cost_centres["Nowhere"].funded.native) ]
        assert_books report
      end
    end

    should "book a leaver's saving on a seat whose position bills another cost centre, leaving neither negative" do
      with_kinds(Saving) do
        elsewhere = euros(100_000, cost_centre: "Elsewhere")
        operation(Operations::TeamPlanning::SetAssignment, person_id: @brook.id, placements: [ { position_id: open_position(cost_centre: "Elsewhere"), allocation: 1 } ])
        save(30_000)
        report = budget

        assert_equal({ "EUR" => 80_000r }, of(report, elsewhere).funded, "Brook sits in Platform, so the saving finds them")
        assert_empty plus(report.cost_centres["Platform"].unbooked.native)
        assert_books report
      end
    end

    should "give a seat no band prices none of a saving, so the priced seats take it" do
      with_kinds(Saving) do
        as_tenant do
          dee = create(:person, tenant: @tenant, name: "Dee Quill")
          people = OrgGraph::CommandHandler.new(actor: SYSTEM)
          people.record_person(dee.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "6", fte: 1.0,
                                                  country: "Atlantis", cost_centre: "Platform")
          people.set_membership(dee.id, @payments, **ESPALIA, allocation: 1.0)
        end
        save(30_000)
        report = budget

        assert_equal({ "EUR" => 80_000r }, of(report, @platform).funded, "Dee has no band, so Brook and Cy take it all, as before")
        assert_books report
      end
    end

    should "give a priced seat whose money is zero none of a saving, leaving what the others can't take unbooked" do
      with_kinds(Saving) do
        as_tenant do
          add_pay_band!(level: @e6, currency: "EUR", period: "year", minimum: 0, midpoint: 0, maximum: 0)
          dee = create(:person, tenant: @tenant, name: "Dee Quill")
          people = OrgGraph::CommandHandler.new(actor: SYSTEM)
          people.record_person(dee.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "6", fte: 1.0,
                                                  country: "Atlantis", cost_centre: "Platform")
          people.set_membership(dee.id, @payments, **ESPALIA, allocation: 1.0)
        end
        save(30_000)
        report = budget

        assert_empty report.unpriced, "Dee's band prices them, at nothing"
        assert_equal({ "EUR" => 80_000r }, of(report, @platform).funded, "Brook and Cy take it all, as before")
        save(180_000)
        report = budget

        assert_equal({ "EUR" => -30_000r }, plus(report.totals.unbooked.native), "Dee takes none of what Brook and Cy can't")
        assert_books report
      end
    end

    should "add up exactly with attrition and the hiring lag, on each basis" do
      operation(Operations::TeamPlanning::SetRule, rule: "on_cost", value: { model: "flat", params: { percent: "10" } })
      operation(Operations::TeamPlanning::SetRule, rule: "attrition", value: { yearly_rate: "0.2" })
      operation(Operations::TeamPlanning::SetRule, rule: "time_to_hire", value: { days: "73" })
      as_tenant { UndatedSeat.call(context: context_for(@planner), params: { plan_id: @plan_id, scenario_id: @year, role_id: @e5.role_id, level_id: @e5.level_id,
                                                                                    unit_id: @payments, fte: 1, basis: "new", cost_centre: "Platform" }) }
      priced = cost
      kinds = priced.forecast.rows.map(&:kind).uniq.sort

      assert_equal %w[attrition time_to_hire], kinds
      assert_books budget

      operation(Operations::TeamPlanning::SetRule, rule: "budget_basis", value: { basis: "base_only" })
      report = budget
      totals = report.totals
      base_pay = plus(*priced.scenario.lines.filter_map { { it.currency => it.base } if it.amount })

      assert_equal plus(base_pay, *priced.forecast.rows.map(&:base)), plus(totals.funded.native, totals.unfunded.native, totals.unbooked.native)
      assert_equal false, report.forecast_on_cost
      assert_books report
    end

    should "flag a base_only saving no seat takes as counted with on-cost, when its kind gives no base" do
      with_kinds(Saving) do
        operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "on_cost", value: { model: "flat", params: { percent: "10" } })
        operation(Operations::TeamPlanning::SetRule, rule: "budget_basis", value: { basis: "base_only" })
        save(55_000)
        taken = budget

        assert_equal [ { "EUR" => 200_000r / 3 }, false ], [ of(taken, @platform).funded, taken.forecast_on_cost ],
                     "Brook's 110,000 of the seats' 165,000 takes two thirds of 55,000 with on-cost, a third of their base"
        save(200_000)
        left = budget

        assert_equal [ { "EUR" => -35_000r }, true ], [ plus(left.totals.unbooked.native), left.forecast_on_cost ], "165,000 taken, the rest whole"
        assert_books left
      end
    end

    should "count a saving with on-cost in a currency its base leaves out, as if it gave no base" do
      with_kinds(SavingWithEmptyBase) do
        operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "on_cost", value: { model: "flat", params: { percent: "10" } })
        operation(Operations::TeamPlanning::SetRule, rule: "budget_basis", value: { basis: "base_only" })
        operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "test_budget_saving_empty_base", value: { amount: "200000", cost_centre: "Platform" })
        report = budget

        assert_equal [ {}, { "EUR" => -35_000r }, true ], [ of(report, @platform).funded, plus(report.totals.unbooked.native), report.forecast_on_cost ],
                     "the seats' 165,000 with on-cost taken, the rest whole"
        assert_books report
      end
    end

    should "book attrition on the base of a filled seat whose on-cost is refused, and add up exactly under base_only" do
      as_tenant do
        add_pay_band!(level: @e6, currency: "USD", period: "year", minimum: 0, midpoint: 150_000, maximum: 200_000)
        dee = create(:person, tenant: @tenant, name: "Dee Quill")
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        people.record_person(dee.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "6", fte: 1.0,
                                                country: "Atlantis", cost_centre: "Platform")
        people.set_membership(dee.id, @payments, **ESPALIA, allocation: 1.0)
      end
      laptop = { model: "itemised", params: { items: [ { name: "Laptop", amount: "2000", currency: "EUR" } ] } }
      operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "on_cost", value: laptop)
      operation(Operations::TeamPlanning::SetRule, rule: "attrition", value: { yearly_rate: "0.2" })
      operation(Operations::TeamPlanning::SetRule, rule: "time_to_hire", value: { days: "73" })
      operation(Operations::TeamPlanning::SetRule, rule: "budget_basis", value: { basis: "base_only" })
      priced = cost
      saving = priced.forecast.rows.find { it.unit_id == @payments && it.cost_centre == "Platform" }
      report = budget
      totals = report.totals
      base_pay = plus(*priced.scenario.lines.filter_map { { it.currency => it.base } if it.base })

      assert_equal({ "USD" => 150_000r }, plus(*priced.scenario.lines.select { it.reason == "on_cost_refused" }.map { { it.currency => it.base } }), "Dee alone is refused")
      assert_predicate saving.base.fetch("USD"), :negative?
      assert_equal 150_000r + saving.base.fetch("USD"), plus(totals.funded.native, totals.unfunded.native).fetch("USD"), "Dee's seat takes its share of the saving"
      assert_equal [ {}, false ], [ plus(totals.unbooked.native), report.forecast_on_cost ]
      assert_equal plus(base_pay, *priced.forecast.rows.map(&:base)), plus(totals.funded.native, totals.unfunded.native, totals.unbooked.native)
      assert_books report
    end

    should "book all of a unit's attrition when its cost centres pay in different currencies" do
      as_tenant do
        add_pay_band!(level: @e6, currency: "USD", period: "year", minimum: 0, midpoint: 150_000, maximum: 200_000)
        dee = create(:person, tenant: @tenant, name: "Dee Quill")
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        people.record_person(dee.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "6", fte: 1.0,
                                                country: "Atlantis", cost_centre: "Ops")
        people.set_membership(dee.id, @payments, **ESPALIA, allocation: 1.0)
      end
      operation(Operations::TeamPlanning::SetRule, rule: "attrition", value: { yearly_rate: "0.2" })
      operation(Operations::TeamPlanning::SetRule, rule: "time_to_hire", value: { days: "73" })
      rows = cost.forecast.rows.select { it.unit_id == @payments }.to_h { [ it.cost_centre, it.cost.keys ] }
      report = budget

      assert_equal({ "Ops" => %w[USD], "Platform" => %w[EUR] }, rows)
      assert_equal({}, plus(report.totals.unbooked.native), "each saving is in the currency of the seats it comes from")
      assert_books report
    end
  end
end
