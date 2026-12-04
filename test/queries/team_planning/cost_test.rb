# frozen_string_literal: true

require "test_helper"

class TeamPlanning::CostTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2025-12-01" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM
  BASE_ON = Date.new(2026, 1, 1)

  # Test-only forecast kinds, standing in for those 10.2 to 10.4 add.
  class Hiring < TeamPlanning::ForecastKind
    def self.rule_name = "test_hiring"
    def self.description = "What each unit's forecast hires cost"
    def self.default = { "per_unit" => "0" }

    def self.forecast(frame)
      frame.map.units.filter_map do |unit|
        per_unit = Rational(frame.rule_at(unit.id)["per_unit"])
        frame.row(unit_id: unit.id, cost_centre: "CC-F", headcount: 1r, cost: { "NZD" => per_unit }, capacity: { "per_fte" => 1r }) if per_unit.positive?
      end
    end
  end

  class Leaving < TeamPlanning::ForecastKind
    def self.rule_name = "test_leaving"
    def self.description = "A tenth of everyone no planned change covers leaves"
    def self.default = {}

    def self.forecast(frame) = frame.map.people.reject { frame.covered?(it.id) }.map { frame.row(unit_id: nil, headcount: Rational(-1, 10)) }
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
      @manager = create(:framework_role, code: "EM", name: "Engineering Manager", track: "management")
      @em5 = create(:framework_level, role_id: @manager.role_id, ordinal: 5, title: "Manager")

      structure.define_taxonomy([ { level_id: departments, name: "Department" }, { level_id: teams, name: "Team" } ], effective_on: "2025-01-01")
      structure.create_unit(@engineering, "Engineering", level_id: departments, effective_on: "2025-01-01")
      structure.create_unit(@payments, "Payments", level_id: teams, parent_id: @engineering, effective_on: "2025-01-01")

      @ada, @brook, @cy, @dee = %w[Ada Brook Cy Dee].map { create(:person, tenant: @tenant, name: "#{it} Quill") }
      people.record_person(@ada.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0,
                                               country: "Mu", cost_centre: "CC-1")
      people.record_person(@brook.id, **ESPALIA, employment_status: "employed", title: "Engineering Manager", level: "5", fte: 0.8,
                                                 country: "Atlantis")
      people.record_person(@cy.id, **ESPALIA, employment_status: "employed", title: "Juggler", level: "5", fte: 1.0)
      people.record_person(@dee.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5",
                                               country: "Atlantis", cost_centre: "CC-2")
      people.set_membership(@ada.id, @engineering, **ESPALIA, allocation: 1.0)
      people.set_membership(@brook.id, @engineering, **ESPALIA, allocation: 0.5)
      people.set_membership(@brook.id, @payments, **ESPALIA, allocation: 0.5)
      people.set_membership(@cy.id, @payments, **ESPALIA, allocation: 1.0)
      people.set_membership(@dee.id, @payments, **ESPALIA, allocation: 1.0)

      band(@e5, "EUR", "year", 100_000)
      band(@e5, "NZD", "month", 10_000, location: "Atlantis")
      band(@e6, "EUR", "year", 130_000)
      band(@em5, "EUR", "hour", 50)
      ReferenceCurrency.create!(currency: "EUR")
      @rate = ExchangeRate.create!(from_currency: "NZD", to_currency: "EUR", rate: "0.5", applies_from: "2025-01-01")

      @planner = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @plan_id = SecureRandom.uuid_v7
      handler.create_plan(@plan_id, name: "Next year", base_on: BASE_ON)
    end
    @year = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, relation: "then", name: "2026", ends_on: "2026-12-31")[:scenario_id]
    # These price open seats from the day they open; the hiring lag has its own tests.
    operation(Operations::TeamPlanning::SetRule, scenario_id: @plan_id, rule: "time_to_hire", value: { days: "0" })
  end

  def as_tenant(tenant = @tenant, &) = ActsAsTenant.with_tenant(tenant, &)

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def handler = TeamPlanning::CommandHandler.new(actor: context_for(@planner))

  def band(level, currency, period, midpoint, location: nil)
    add_pay_band!(level:, location:, currency:, period:, minimum: 0, midpoint:, maximum: midpoint * 2)
  end

  def operation(operation, scenario_id: @year, **params)
    as_tenant { operation.call(context: context_for(@planner), params: { plan_id: @plan_id, scenario_id:, **params }.compact) }
  end

  def open_position(level: @e5, unit_id: @engineering, fte: 1, basis: "new")
    operation(UndatedSeat, role_id: level.role_id, level_id: level.level_id, unit_id:, fte:, basis:)[:position_id]
  end

  def cost(scenario_id = @year)
    as_tenant { TeamPlanning::Cost.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id:).call }
  end

  def lines(priced, seat_id) = priced.lines.select { it.seat_id == seat_id }

  def with_kinds(*kinds)
    kinds.each { TeamPlanning::RuleKinds.register(it) }
    yield
  ensure
    kinds.each { TeamPlanning::RuleKinds.unregister(it) }
  end

  def add_up(parts) = [ parts.actual, parts.planned, parts.forecast ].reduce { TeamPlanning::Cost.plus(_1, _2) }

  # A part may name a currency at zero that the total doesn't.
  def assert_adds_up(parts, message = nil)
    sum = add_up(parts)
    (sum.native.keys | parts.total.native.keys).each do |currency|
      assert_equal parts.total.native.fetch(currency, 0r), sum.native.fetch(currency, 0r), "#{message} #{currency}"
    end
    assert_equal parts.total.converted, sum.converted, message
  end

  def amounts(priced, seat_id) = lines(priced, seat_id).map(&:amount)

  should "price each seat at its band's midpoint for a full-time year, by level and country, in the band's own currency" do
    report = cost

    assert_equal BASE_ON..Date.new(2026, 12, 31), report.period
    assert_equal [ 100_000r ], amounts(report.scenario, @ada.id)
    assert_equal [ 41_600r, 41_600r ], amounts(report.scenario, @brook.id), "an hourly band at 2080 hours, at 0.8 FTE, split by allocation"
    assert_equal [ 120_000r ], amounts(report.scenario, @dee.id), "the country's own band, monthly"
    assert_equal({ "EUR" => 183_200r, "NZD" => 120_000r }, report.scenario.total.native)

    ada = lines(report.scenario, @ada.id).sole
    assert_equal [ "own", "Any location", 365, 1r ], [ ada.level_source, ada.band.location_name, ada.days, ada.share ]
    assert_equal [ "Atlantis", 2_080r ], [ lines(report.scenario, @dee.id).sole.band.location_name, lines(report.scenario, @brook.id).first.hours_per_year ]
  end

  should "convert each total once, to the reference currency at the period's start, exactly" do
    report = cost

    assert_equal "EUR", report.reference_currency
    assert_equal 243_200r, report.scenario.total.converted
    assert_kind_of Rational, report.scenario.total.converted
  end

  should "leave a total unconverted and name the missing rate, never a partial sum" do
    as_tenant { @rate.destroy! }
    total = cost.scenario.total

    assert_nil total.converted
    assert_equal [ "There is no exchange rate from NZD to EUR in force on 2026-01-01" ], total.missing
    assert_equal({ "EUR" => 183_200r, "NZD" => 120_000r }, total.native)
  end

  should "list a seat no band prices as unpriced with its reason, and never count it as zero" do
    report = cost

    assert_equal [ [ @cy.id, "no_level" ] ], report.scenario.unpriced.map { [ it.seat_id, it.reason ] }
    assert_nil lines(report.scenario, @cy.id).sole.amount

    as_tenant { PayBand.where(level_id: @em5.level_id).destroy_all }
    assert_equal %w[no_band no_band], lines(cost.scenario, @brook.id).map(&:reason)
  end

  should "say an open seat is unpriced because its level has left the framework, when no band made from the level covers it" do
    position = open_position(level: @em5)
    as_tenant do
      PayBand.where(level_id: @em5.level_id).destroy_all
      FrameworkState::Level.find_by(level_id: @em5.level_id).destroy!
    end

    assert_equal %w[level_left], cost.scenario.unpriced.select { it.position_id == position }.map(&:reason).uniq
    assert_includes TeamPlanning::Cost::REASONS["level_left"], "or one for every role and level"

    as_tenant { PayBand.new(currency: "NZD", period: "year", minimum: 1, midpoint: 2, maximum: 3).tap { it.match_on }.then { save_planning_input!(:pay_bands, it) } }
    assert_empty cost.scenario.unpriced.select { it.position_id == position }
  end

  should "sum units, cost centres and the grand total to the same figure, with no unit and no cost centre counted" do
    place_cy = open_position(unit_id: @payments)
    operation(Operations::TeamPlanning::SetAssignment, person_id: @cy.id, placements: [ { position_id: place_cy, allocation: 1 } ])
    operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [])
    open_position(unit_id: @engineering, fte: 0.5)

    [ cost.scenario, cost.baseline ].each do |priced|
      [ priced.units, priced.cost_centres ].each do |buckets|
        assert_equal priced.total.native, buckets.values.flat_map { it.native.to_a }.group_by(&:first).transform_values { it.sum(&:last) }.sort.to_h
        assert_equal priced.total.converted, buckets.values.sum(&:converted)
      end
    end
    scenario = cost.scenario
    assert_includes scenario.units.keys, nil, "Ada, placed nowhere, counts under no unit"
    assert_includes scenario.cost_centres.keys, nil
    assert_equal scenario.total.converted - scenario.units[nil].converted, scenario.units_with_below[@engineering].converted,
                 "Payments sits under Engineering, and only Ada is in no unit"
  end

  def cost_centre_rules(*entries, unit_id: nil)
    operation(Operations::TeamPlanning::SetRule, unit_id:, rule: "cost_centre", value: { entries: })
  end

  def position_cost_centre(priced, position_id)
    as_tenant do
      base = TeamPlanning::Baseline.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id)).structure
      TeamPlanning::PositionCostCentres.new(priced.map, tenant_id: @tenant.id, base:, titles: Integrations::HrisTitleResolution.new(@tenant))
                                       .of(priced.map.positions.find { it.id == position_id })
    end
  end

  def open_cost_centre(priced, position_id) = lines(priced, position_id).sole.then { [ it.cost_centre, it.cost_centre_source, it.cost_centre_rule ] }

  should "put an open seat under its position's own cost centre first, then an untouched occupant's" do
    labelled = operation(UndatedSeat, role_id: @engineer.role_id, level_id: @e5.level_id, unit_id: @engineering,
                                                                fte: 1, basis: "new", cost_centre: "Platform")[:position_id]
    shared = open_position
    operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { position_id: labelled, allocation: 0.5 },
                                                                                        { position_id: shared, allocation: 0.5 } ])
    cost_centre_rules({ unit_id: @engineering, cost_centre: "Engineering" })

    assert_equal [ "Platform", "position", nil ], open_cost_centre(cost.scenario, labelled), "its own label beats Ada's CC-1"
    assert_equal [ "CC-1", "person", nil ], open_cost_centre(cost.scenario, shared), "Ada still sits in Engineering at E5 and brings CC-1"

    operation(UndatedSeat, position_id: shared, role_id: @engineer.role_id, level_id: @e5.level_id,
                                                     unit_id: @payments, fte: 1, basis: "new")
    assert_equal [ "Engineering", "rule", 0 ], open_cost_centre(cost.scenario, shared), "moved to Payments, Ada no longer brings hers"
  end

  should "put an unfilled position under the last cost centre entry that matches at its unit, and none without one" do
    seat = open_position(unit_id: @payments)
    assert_equal [ nil, "none", nil ], open_cost_centre(cost.scenario, seat)

    cost_centre_rules({ unit_id: @payments, cost_centre: "Payments" },
                      { unit_id: @engineering, role_family_id: @engineer.role_family_id, cost_centre: "Engineering" },
                      { role_id: @manager.role_id, cost_centre: "Managers" })

    assert_equal [ "Engineering", "rule", 1 ], open_cost_centre(cost.scenario, seat), "Payments sits under Engineering"
    assert_includes cost.scenario.cost_centres.keys, "Engineering"
    assert_equal({ "unit_id" => @engineering, "role_family_id" => @engineer.role_family_id }, position_cost_centre(cost.scenario, seat).rule_matcher)
  end

  should "match an open position's level number, and never decide it by a location it does not have" do
    senior, staff = open_position(unit_id: @payments), open_position(level: @e6, unit_id: @payments)
    cost_centre_rules({ unit_id: @engineering, cost_centre: "Engineering" }, { level_ordinal: 6, cost_centre: "Staff" },
                      { location: "Mu", cost_centre: "Mu" })

    assert_equal [ [ "Engineering", "rule", 0 ], [ "Staff", "rule", 1 ] ], [ senior, staff ].map { open_cost_centre(cost.scenario, it) }
  end

  def person_cost_centre(priced, person_id) = lines(priced, person_id).map { [ it.cost_centre, it.cost_centre_source, it.cost_centre_rule ] }.uniq

  def move(person, unit_id) = operation(Operations::TeamPlanning::SetAssignment, person_id: person.id, placements: [ { unit_id:, allocation: 1 } ])

  context "a person's cost centre" do
    setup do
      entries = [ { role_family_id: @engineer.role_family_id, cost_centre: "Engineering" },
                  { role_family_id: SecureRandom.uuid_v7, cost_centre: "Product" }, { unit_id: @payments, cost_centre: "Payments" } ]
      as_tenant { Operations::Tenants::SetPlanningRule.call(context: context_for(@planner), params: { rule: "cost_centre", value: { entries: } }) }
    end

    should "come from the last entry that matches, as in the worked example, for someone with none of their own" do
      today = cost(@plan_id).scenario

      assert_equal [ [ "Payments", "rule", 2 ] ], person_cost_centre(today, @cy.id), "Cy has none, so the rules decide even in Today"
      assert_equal({ "unit_id" => @payments }, lines(today, @cy.id).sole.cost_centre_matcher)
      cy_engineer = operation(UndatedSeat, role_id: @engineer.role_id, level_id: @e5.level_id, unit_id: @engineering,
                                                                     fte: 1, basis: "new")[:position_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: @cy.id, placements: [ { position_id: cy_engineer, allocation: 1 } ])
      assert_equal [ [ "Engineering", "rule", 0 ] ], person_cost_centre(cost.scenario, @cy.id), "an engineer outside Payments"
      operation(UndatedSeat, position_id: cy_engineer, role_id: @engineer.role_id, level_id: @e5.level_id,
                                                       unit_id: @payments, fte: 1, basis: "new")
      assert_equal [ [ "Payments", "rule", 2 ] ], person_cost_centre(cost.scenario, @cy.id), "the department entry has the last word"
    end

    should "give a placeholder hire what the open half of its position reads, an untouched occupant's real one before the entries" do
      seat = open_position
      operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { position_id: seat, allocation: 0.5 } ])
      assert_equal [ [ "CC-1", "person", nil ] ], person_cost_centre(cost.scenario, seat), "the open half takes Ada's"

      hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Payments engineer", fte: 0.5)[:placeholder_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: seat, allocation: 1 } ])

      assert_equal [ [ "CC-1", "person", nil ] ], person_cost_centre(cost.scenario, hire), "not the Engineering entry"
    end

    should "count a seat at a new level as a change for someone priced at their position's level" do
      eve = create(:person, tenant: @tenant, name: "Eve Quill")
      as_tenant do
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        people.record_person(eve.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "9", fte: 1.0, cost_centre: "CC-3")
        people.set_membership(eve.id, @payments, **ESPALIA, allocation: 1.0)
      end
      cost_centre_rules({ level_ordinal: 5, cost_centre: "Seniors" })
      assert_equal [ [ "CC-3", "person", nil ] ], person_cost_centre(cost.scenario, eve.id), "no level of her own and no seat yet"

      seat = operation(UndatedSeat, role_id: @engineer.role_id, level_id: @e5.level_id, unit_id: @payments,
                                                              fte: 1, basis: "new")[:position_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: eve.id, placements: [ { position_id: seat, allocation: 1 } ])

      assert_equal [ [ "Seniors", "rule", 0 ] ], person_cost_centre(cost.scenario, eve.id), "priced at the seat's level 5, so the level entry applies"
    end

    should "stay a real one the plan leaves untouched, in Today and in a scenario, whatever the rules say" do
      operation(Operations::TeamPlanning::SetPlanValue, person_id: @dee.id, field: "fte", value: "0.5")

      [ cost(@plan_id).scenario, cost.scenario, cost.baseline ].each do |priced|
        assert_equal [ [ "CC-1", "person", nil ] ], person_cost_centre(priced, @ada.id)
        assert_equal [ [ "CC-2", "person", nil ] ], person_cost_centre(priced, @dee.id), "a changed FTE alone changes nothing; Dee sits in Payments"
      end
    end

    should "take the entry for where the plan moves them, or keep the real one when no entry matches there" do
      move(@ada, @payments)
      assert_equal [ [ "Payments", "rule", 2 ] ], person_cost_centre(cost.scenario, @ada.id)
      assert_equal [ [ "CC-1", "person", nil ] ], person_cost_centre(cost.baseline, @ada.id)

      cost_centre_rules({ unit_id: @engineering, role_id: @manager.role_id, cost_centre: "Managers" })
      assert_equal [ [ "CC-1", "person", nil ] ], person_cost_centre(cost.scenario, @ada.id), "never blank because the rules were silent"
    end

    should "take a location entry only once the plan changes them some other way, as a plan cannot relocate a person yet" do
      cost_centre_rules({ unit_id: @payments, cost_centre: "Payments" }, { location: " mu ", cost_centre: "Mu" })
      assert_equal [ [ "CC-1", "person", nil ] ], person_cost_centre(cost.scenario, @ada.id), "untouched, so the location entry waits"

      move(@ada, @payments)
      assert_equal [ [ "Mu", "rule", 1 ] ], person_cost_centre(cost.scenario, @ada.id)
      assert_equal({ "location" => "mu" }, lines(cost.scenario, @ada.id).sole.cost_centre_matcher)
    end

    should "count someone a scoped plan brings in from outside it as changed, as Today holds them outside" do
      operation(Operations::TeamPlanning::SetPlanScope, unit_ids: [ @payments ])
      [ cost(@plan_id).scenario, cost.scenario, cost.baseline ].each do |priced|
        assert_empty lines(priced, @ada.id), "the cost read names nobody outside the scope"
      end
      move(@ada, @payments)

      assert_equal [ [ "Payments", "rule", 2 ] ], person_cost_centre(cost.scenario, @ada.id)
      assert_equal [ [ "CC-2", "person", nil ] ], person_cost_centre(cost.scenario, @dee.id), "Dee was inside all along"
    end

    should "be read again when the plan changes their level, and take a changed person's position label first" do
      cost_centre_rules({ level_ordinal: 6, cost_centre: "Staff" })
      operation(Operations::TeamPlanning::SetPlannedLevel, person_id: @dee.id, level: "6")
      assert_equal [ [ "Staff", "rule", 0 ] ], person_cost_centre(cost.scenario, @dee.id)

      labelled = operation(UndatedSeat, role_id: @engineer.role_id, level_id: @e5.level_id, unit_id: @payments,
                                                                  fte: 1, basis: "new", cost_centre: "Platform")[:position_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: @dee.id, placements: [ { position_id: labelled, allocation: 1 } ])
      assert_equal [ [ "Platform", "position", nil ] ], person_cost_centre(cost.scenario, @dee.id)
    end

    should "total the same by unit and by cost centre as overall, per currency" do
      move(@ada, @payments)
      open_position(unit_id: @payments)

      [ cost(@plan_id).scenario, cost.scenario, cost.baseline ].each do |priced|
        assert_operator priced.cost_centres.size, :>, 1
        %i[units cost_centres].each do |scope|
          summed = priced.public_send(scope).values.flat_map { it.native.to_a }.each_with_object(Hash.new(0r)) { |(currency, amount), sum| sum[currency] += amount }
          assert_equal priced.total.native, summed, scope
        end
      end
    end
  end

  should "give a placeholder hire their position's cost centre, as they have none of their own" do
    seat = operation(UndatedSeat, role_id: @engineer.role_id, level_id: @e5.level_id, unit_id: @payments,
                                                            fte: 1, basis: "new", cost_centre: "Platform")[:position_id]
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Payments engineer", fte: 1)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: seat, allocation: 1 } ])

    assert_equal [ [ "Platform", "position" ] ], lines(cost.scenario, hire).map { [ it.cost_centre, it.cost_centre_source ] }.uniq
  end

  should "price a filled position at its occupant's level, falling back to the position's and saying so" do
    seat = open_position(level: @e6, unit_id: @payments)
    operation(Operations::TeamPlanning::SetAssignment, person_id: @cy.id, placements: [ { position_id: seat, allocation: 1 } ])
    operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { position_id: seat, allocation: 1 } ])
    scenario = cost.scenario

    assert_equal [ [ @e6.level_id, "position", 130_000r ] ], lines(scenario, @cy.id).map { [ it.level_id, it.level_source, it.amount ] }
    assert_equal [ [ @e5.level_id, "own", 100_000r ] ], lines(scenario, @ada.id).map { [ it.level_id, it.level_source, it.amount ] }
    assert_empty lines(scenario, seat), "two people fill it, so no open seat costs anything"
  end

  should "price a planned promotion at the planned level" do
    operation(Operations::TeamPlanning::SetPlannedLevel, person_id: @ada.id, level: "6")
    ada = lines(cost.scenario, @ada.id).sole

    assert_equal [ @e6.level_id, "planned", 130_000r ], [ ada.level_id, ada.level_source, ada.amount ]
  end

  should "split a seat at the leaving date, so a leaver and their backfill cost one seat between them" do
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat, leaves_on: "2026-07-01")
    report = cost
    ada, backfill = lines(report.scenario, @ada.id).sole, lines(report.scenario, seat).sole

    assert_equal [ BASE_ON..Date.new(2026, 7, 1), Date.new(2026, 7, 2)..Date.new(2026, 12, 31) ], [ ada.held, backfill.held ]
    assert_equal 100_000r, ada.amount + backfill.amount
    assert_equal({ "EUR" => 0r, "NZD" => 0r }, report.difference.native)
  end

  should "start a placeholder hired into a backfill the day after its leaver goes, so the two never cost the same day" do
    seat = open_position(basis: "backfill")
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: seat, allocation: 1 } ])
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat, leaves_on: "2026-07-01")
    scenario = cost.scenario
    ada, placeholder = lines(scenario, @ada.id).sole, lines(scenario, hire).sole

    assert_equal [ BASE_ON..Date.new(2026, 7, 1), Date.new(2026, 7, 2)..Date.new(2026, 12, 31) ], [ ada.held, placeholder.held ]
    assert_equal 100_000r, ada.amount + placeholder.amount
  end

  should "start a placeholder with its seat when the seat has room for it beside the leaver" do
    seat = open_position(basis: "backfill")
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 0.2)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: seat, allocation: 1 } ])
    operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: seat, leaves_on: "2026-07-01")
    scenario = cost.scenario

    assert_equal [ BASE_ON..Date.new(2026, 12, 31) ], lines(scenario, hire).map(&:held)
    assert_equal [ [ 0.8r, Date.new(2026, 7, 2)..Date.new(2026, 12, 31) ] ], lines(scenario, seat).map { [ it.fte, it.held ] },
                 "the leaver's share opens after them"
  end

  # Seat FTE, leavers as [person, FTE, last day], the placeholder's FTE, and
  # the FTE-days the seat holds short: a placeholder with no room waits for
  # its last leaver whole.
  BACKFILL_MIXES = {
    "a full-time leaver and a full-time placeholder" => [ 1, [ [ :ada, "1", "2026-07-01" ] ], 1 ],
    "a placeholder that fits beside its leaver" => [ 1, [ [ :ada, "0.8", "2026-07-01" ] ], 0.2 ],
    "a placeholder too big to fit beside its leaver" => [ 1, [ [ :ada, "0.8", "2026-07-01" ] ], 0.5 ],
    "two leavers and a placeholder with no room" => [ 1, [ [ :ada, "0.5", "2026-03-31" ], [ :dee, "0.5", "2026-09-30" ] ], 1 ],
    "two leavers and a placeholder the first leaver's share makes room for" =>
      [ 1, [ [ :ada, "0.5", "2026-03-31" ], [ :dee, "0.5", "2026-09-30" ] ], 0.5 ],
    "a part-time seat" => [ 0.5, [ [ :ada, "0.5", "2026-07-01" ] ], 0.5 ],
    "an undated leaver beside a dated one" => [ 1, [ [ :ada, "0.5", nil ], [ :dee, "0.5", "2026-09-30" ] ], 0.5 ]
  }.freeze

  # Capacity's reasons for a place not counted in the step's end state; no
  # capacity model is chosen here, so the rest read "no_model".
  OUT_OF_POST = %w[leaving not_started].freeze

  BACKFILL_MIXES.each do |mix, (seat_fte, leaving, hire_fte)|
    should "count and pay a backfill seat for exactly what it holds on every day, with #{mix}" do
      seat = open_position(fte: seat_fte, basis: "backfill")
      leavers = leaving.map do |name, fte, leaves_on|
        person = instance_variable_get(:"@#{name}")
        operation(Operations::TeamPlanning::SetPlanValue, person_id: person.id, field: "fte", value: fte)
        operation(Operations::TeamPlanning::SetDeparture, person_id: person.id, position_id: seat, leaves_on:)
        person.id
      end
      hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: hire_fte)[:placeholder_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: seat, allocation: 1 } ])
      report = cost.scenario
      held = [ seat, hire, *leavers ].flat_map { lines(report, it) }
      counted = ->(day) { held.select { it.held&.cover?(day) }.sum(0r) { it.fte * it.fraction } }
      year = BASE_ON..Date.new(2026, 12, 31)

      year.each { |day| assert_equal Rational(seat_fte.to_s), counted.(day), "#{mix} on #{day}" }
      held.group_by(&:currency).each do |currency, priced|
        by_day = year.sum(0r) { |day| priced.select { it.held&.cover?(day) }.sum(0r) { it.yearly * it.fte * it.fraction / it.year_days } }
        assert_equal by_day, priced.sum(0r, &:base), "#{mix} in #{currency}"
      end
      report = as_tenant { TeamPlanning::Capacity.split(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year) }.report
      at_end = report.seats.select { [ seat, hire, *leavers ].include?(it.seat.id) }
                     .sum(0r) { |row| row.places.reject { OUT_OF_POST.include?(it.reason) }.sum(0r) { row.seat.fte * it.place.allocation } }
      assert_equal counted.(year.end), at_end, "capacity counts the seat as cost holds it on the step's last day"
    end
  end

  def currencies(seat_id = @seat) = lines(cost.scenario, seat_id).map(&:currency).uniq

  context "the country an open seat is priced at" do
    setup do
      @seat = open_position(basis: "backfill")
      operation(Operations::TeamPlanning::SetDeparture, person_id: @dee.id, position_id: @seat, leaves_on: "2026-06-30")
    end

    should "price a backfill no one is in post in at its leaver's country, before a band for any location" do
      backfill = lines(cost.scenario, @seat).sole

      assert_equal [ "NZD", "Atlantis", Date.new(2026, 7, 1)..Date.new(2026, 12, 31) ], [ backfill.currency, backfill.band.location, backfill.held ]
    end

    should "price a backfill whose leaver has no country, and a new seat, at a band for any location" do
      other = open_position(basis: "backfill")
      operation(Operations::TeamPlanning::SetDeparture, person_id: @cy.id, position_id: other, leaves_on: "2026-06-30")

      assert_equal [ [ "EUR" ], [ "EUR" ] ], [ currencies(other), currencies(open_position) ]
    end

    should "take the country of the leaver with the largest FTE when several leave it" do
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM).change_employment(@ada.id, fte: 0.5, employment_type: "part_time", **ESPALIA)
      end
      operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: @seat, leaves_on: "2026-03-31")

      assert_equal [ "NZD" ], currencies, "Ada leaves first at 0.5 FTE in Mu, Dee after her full-time in Atlantis"
    end

    should "pass over a larger leaver with no country for the largest that has one" do
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM).change_employment(@dee.id, fte: 0.5, employment_type: "part_time", **ESPALIA)
      end
      operation(Operations::TeamPlanning::SetDeparture, person_id: @cy.id, position_id: @seat, leaves_on: "2026-03-31")

      assert_equal [ "NZD" ], currencies, "Cy leaves full-time with no country, Dee at 0.5 FTE in Atlantis"
    end

    should "price a placeholder hired into it, and the part it bridges before the hire starts, at its leaver's country" do
      as_tenant do
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        [ @dee, @cy ].each { people.change_employment(it.id, fte: 0.5, employment_type: "part_time", **ESPALIA) }
      end
      operation(Operations::TeamPlanning::SetDeparture, person_id: @cy.id, position_id: @seat, leaves_on: "2026-09-30")
      hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: @seat, allocation: 1 } ])
      scenario = cost.scenario

      assert_equal [ [ "NZD", Date.new(2026, 10, 1)..Date.new(2026, 12, 31) ] ], lines(scenario, hire).map { [ it.currency, it.held ] }
      assert_includes lines(scenario, @seat).map { [ it.currency, it.held ] }, [ "NZD", Date.new(2026, 7, 1)..Date.new(2026, 9, 30) ]
    end

    should "price a placeholder in a position with no leaver to take a country from at none, as no command gives it one" do
      as_tenant { band(@e5, "NZD", "year", 150_000, location: "Mu") }
      fresh = open_position
      beside = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 0.6)[:placeholder_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { position_id: @seat, allocation: 0.4 } ])
      operation(Operations::TeamPlanning::SetAssignment, person_id: beside, placements: [ { position_id: @seat, allocation: 1 } ])
      hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
      operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: fresh, allocation: 1 } ])

      assert_equal [ [ "EUR" ], [ "EUR" ] ], [ currencies(hire), currencies(beside) ], "Ada, in post beside it, is in Mu"
    end

    should "price the open part of a seat a person is in post in at none, as before" do
      operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { position_id: @seat, allocation: 0.4 } ])

      assert_equal [ "EUR" ], currencies
    end

    should "read its on-cost at its leaver's country" do
      operation(Operations::TeamPlanning::SetRule, unit_id: @engineering, rule: "on_cost",
                                                   value: { model: "by_country", params: { percents: { "Atlantis" => "20" }, otherwise: "10" } })
      backfill = lines(cost.scenario, @seat).sole

      assert_equal backfill.base / 5, backfill.on_cost.amount
    end

    should "list it as unpriced when no band covers its leaver's country or any location, and never count it as zero" do
      as_tenant { PayBand.where(level_id: @e5.level_id).destroy_all }
      scenario = cost.scenario

      assert_equal [ [ "no_band", nil ] ], lines(scenario, @seat).map { [ it.reason, it.amount ] }
      assert_includes scenario.unpriced.map(&:seat_id), @seat
    end

    should "price an archived plan's backfill at its leaver's country from the plan's own copy of the bands" do
      operation(Operations::TeamPlanning::ArchivePlan, scenario_id: nil)
      as_tenant do
        atlantis = PayBand.find_by(level_id: @e5.level_id, location_key: "atlantis")
        save_planning_input!(:pay_bands, atlantis.tap { it.midpoint = 20_000 })
      end
      backfill = lines(cost.scenario, @seat).sole

      assert_equal [ "NZD", 10_000 ], [ backfill.currency, backfill.band.midpoint ]
    end
  end

  should "price a position with no FTE recorded as a full-time seat" do
    seat = TeamPlanning::Events::PositionSet.stub(:fte!, nil) { open_position(basis: "backfill") }
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat, leaves_on: "2026-07-01")
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: seat, allocation: 1 } ])

    assert_equal [ Date.new(2026, 7, 2)..Date.new(2026, 12, 31) ], lines(cost.scenario, hire).map(&:held)
    report = as_tenant { TeamPlanning::Capacity.split(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year) }.report
    assert_not_includes report.seats.find { it.seat.id == hire }.places.map(&:reason), "not_started"
  end

  should "start a placeholder hired into a backfill with the step when its leaver has no date" do
    seat = open_position(basis: "backfill")
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: seat, allocation: 1 } ])
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat)

    assert_equal [ BASE_ON..Date.new(2026, 12, 31) ], lines(cost.scenario, hire).map(&:held)
  end

  should "have a leaver with no date cost nothing in the step, and their backfill the whole of it" do
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat)
    scenario = cost.scenario

    assert_equal [ 0r ], amounts(scenario, @ada.id)
    assert_equal [ 100_000r ], amounts(scenario, seat)
  end

  should "have a backfill replace a leaver with no date before one with a date" do
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetAssignment, person_id: @dee.id, placements: [])
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat, leaves_on: "2026-07-01")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @dee.id, position_id: seat)

    assert_equal [ [ 1r, BASE_ON..Date.new(2026, 12, 31) ] ], lines(cost.scenario, seat).map { [ it.fte, it.held ] }
  end

  should "open each leaver's part of a backfill the day after that leaver goes" do
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat, leaves_on: "2026-09-30")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: seat, leaves_on: "2026-06-30")

    assert_equal [ [ 0.8r, Date.new(2026, 7, 1)..Date.new(2026, 12, 31) ], [ 0.2r, Date.new(2026, 10, 1)..Date.new(2026, 12, 31) ] ],
                 lines(cost.scenario, seat).map { [ it.fte, it.held ] }
  end

  should "hold all step the part of a backfill no leaver opens" do
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: seat, leaves_on: "2026-07-01")

    assert_equal [ [ 0.8r, Date.new(2026, 7, 2)..Date.new(2026, 12, 31) ], [ 0.2r, BASE_ON..Date.new(2026, 12, 31) ] ],
                 lines(cost.scenario, seat).map { [ it.fte, it.held ] }
  end

  should "never hold a backfill before its step starts, when a moved period leaves the leaving date behind it" do
    later = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, parent_id: @year, relation: "then", name: "2027",
                                                              ends_on: "2027-12-31")[:scenario_id]
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, scenario_id: later, person_id: @ada.id, position_id: seat, leaves_on: "2027-03-31")
    # A date edit now refuses to strand a departure, but a plan written before it may hold one.
    as_tenant do
      Rails.configuration.event_store.with_metadata(tenant_id: @tenant.id) do
        Rails.configuration.event_store.publish(
          TeamPlanning::Events::ScenarioPeriodSet.new(data: {
            plan_id: @plan_id, scenario_id: @year, starts_on: BASE_ON.iso8601, ends_on: "2027-06-30",
            previous_starts_on: BASE_ON.iso8601, previous_ends_on: "2026-12-31", set_by_id: @planner.person.id
          }),
          stream_name: EventStreamNaming.plan_stream(@plan_id)
        )
      end
    end
    scenario = cost(later).scenario

    assert_equal Date.new(2027, 7, 1)..Date.new(2027, 12, 31), lines(scenario, seat).sole.held
    assert_equal [ 0 ], lines(scenario, @ada.id).map(&:days)
  end

  # Lines are compared without the ids each plan mints for its own positions.
  def figures(report)
    priced = ->(side) { [ side.total, side.units, side.cost_centres, side.lines.map { it.to_h.except(:seat_id, :position_id) } ] }
    { period: report.period, scenario: priced.(report.scenario), baseline: priced.(report.baseline), difference: report.difference }
  end

  # The same changes in a plan whose first step starts on starts_on.
  def first_step_figures(base_on:, starts_on:)
    @plan_id = SecureRandom.uuid_v7
    as_tenant { handler.create_plan(@plan_id, name: "Gap", base_on:) }
    @year = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, relation: "then", name: "2026",
                                                               starts_on:, ends_on: "2026-12-31")[:scenario_id]
    operation(Operations::TeamPlanning::SetPlannedLevel, person_id: @ada.id, level: "6")
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @dee.id, position_id: seat, leaves_on: "2026-07-01")
    open_position(unit_id: @payments, fte: 0.5)
    figures(cost)
  end

  should "price a first step that starts after the base date as if the base were its start" do
    gap = first_step_figures(base_on: "2026-01-01", starts_on: "2026-02-14")
    moved = first_step_figures(base_on: "2026-02-14", starts_on: "2026-02-14")

    assert_equal Date.new(2026, 2, 14)..Date.new(2026, 12, 31), gap[:period]
    assert_equal moved, gap
    assert_not_equal first_step_figures(base_on: "2026-01-01", starts_on: "2026-01-01")[:scenario], gap[:scenario]
  end

  context "a step with no end date" do
    setup do
      open_position(unit_id: @payments, fte: 0.5)
      @open = SecureRandom.uuid_v7
      as_tenant { handler.fork_scenario(@plan_id, @open, parent_id: @year, relation: "then", name: "2027") }
    end

    def figures(report) = [ report.period, report.scenario.total, report.baseline.total, report.forecast.total ]

    should "price over the twelve months the horizon shows, as the same step ending there would" do
      open = cost(@open)
      assert_equal [ Date.new(2027, 1, 1)..Date.new(2027, 12, 31), true, 12 ], [ open.period, open.open_ended, open.horizon_months ]

      as_tenant { handler.set_scenario_period(@plan_id, @open, ends_on: "2027-12-31") }
      ended = cost(@open)

      assert_equal figures(ended), figures(open)
      assert_equal [ false, nil ], [ ended.open_ended, ended.horizon_months ]
    end

    should "run over the tenant's horizon, and the plan's own over it" do
      as_tenant { PlanningRuleDefault.create!(rule: "open_step_horizon", value: { "months" => "6" }) }
      assert_equal [ Date.new(2027, 1, 1)..Date.new(2027, 6, 30), 6 ], cost(@open).then { [ it.period, it.horizon_months ] }

      operation(Operations::TeamPlanning::SetRule, scenario_id: @plan_id, rule: "open_step_horizon", value: { months: "18" })
      assert_equal [ Date.new(2027, 1, 1)..Date.new(2028, 6, 30), 18 ], cost(@open).then { [ it.period, it.horizon_months ] }
      assert_equal BASE_ON..Date.new(2026, 12, 31), cost.period, "a step with an end keeps it"
    end

    should "run to an end once one is set, whatever the horizon" do
      as_tenant { handler.set_scenario_period(@plan_id, @open, ends_on: "2027-03-31") }
      report = cost(@open)

      assert_equal [ Date.new(2027, 1, 1)..Date.new(2027, 3, 31), false, nil ], [ report.period, report.open_ended, report.horizon_months ]
    end

    should "take the run rate at its end on the last day of the months shown, as the same step ending there would" do
      open = cost(@open).at_end
      assert_equal Date.new(2027, 12, 31), open.on

      as_tenant { handler.set_scenario_period(@plan_id, @open, ends_on: "2027-12-31") }
      ended = cost(@open).at_end

      assert_equal [ ended.scenario.total, ended.baseline.total, ended.forecast.total ],
                   [ open.scenario.total, open.baseline.total, open.forecast.total ]
    end

    should "price an alternative sharing the open period over the same horizon" do
      lean = SecureRandom.uuid_v7
      as_tenant { handler.fork_scenario(@plan_id, lean, parent_id: @open, relation: "instead", name: "Lean 2027") }

      assert_equal figures(cost(@open)), figures(cost(lean))
      assert cost(lean).open_ended
    end

    should "spread each amount over a finite count of days" do
      report = cost(@open)

      assert_equal 365, report.period.count
      assert_not_empty report.scenario.total.native
      assert report.scenario.total.native.values.all? { it.to_f.finite? && it.positive? }, "every currency's total is a finite amount"
    end
  end

  should "set the scenario beside the baseline over the same days, with the difference" do
    open_position(unit_id: @payments, fte: 0.5)
    report = cost

    assert_equal({ "EUR" => 183_200r, "NZD" => 120_000r }, report.baseline.total.native)
    assert_equal({ "EUR" => 50_000r, "NZD" => 0r }, report.difference.native)
    assert_equal 50_000r, report.difference.converted
  end

  should "add the on-cost its unit's rule sets, scaled with the seat, and read hours from the working-hours rule" do
    operation(Operations::TeamPlanning::SetRule, unit_id: @engineering, rule: "on_cost", value: { model: "flat", params: { percent: "10" } })
    operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "working_hours", value: { hours_per_year: "1950" })
    scenario = cost.scenario

    assert_equal [ 110_000r ], amounts(scenario, @ada.id)
    assert_equal [ [ 45_760r, 2_080r ], [ 39_000r + 3_900r, 1_950r ] ],
                 lines(scenario, @brook.id).sort_by { it.unit_id == @engineering ? 0 : 1 }.map { [ it.amount, it.hours_per_year ] },
                 "Payments sits under Engineering, so it takes Engineering's on-cost"
    assert_equal [ "10% of base pay" ], lines(scenario, @ada.id).sole.on_cost.working.map(&:label)
  end

  should "list a seat its on-cost rule can't price as unpriced, and still price the rest" do
    fixed = { model: "itemised", params: { items: [ { name: "Laptop", amount: "2000", currency: "EUR" } ] } }
    operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "on_cost", value: fixed)
    scenario = cost.scenario

    dee = lines(scenario, @dee.id).sole
    assert_equal [ "on_cost_refused", 120_000r, nil ], [ dee.reason, dee.base, dee.amount ]
    assert_equal 41_600r + 800r, lines(scenario, @brook.id).find { it.unit_id == @payments }.amount, "a EUR seat takes the fixed amount at its share"
    assert_equal({ "EUR" => 184_000r }, scenario.total.native)
  end

  should "state when the bands last changed, since a plan reprices live" do
    travel_to Time.utc(2026, 1, 5, 9)
    as_tenant { save_planning_input!(:pay_bands, PayBand.find_by(level_id: @e5.level_id, location_key: "").tap { it.midpoint = 110_000 }) }

    report = cost
    assert_equal Time.utc(2026, 1, 5, 9), report.bands_changed_at
    assert_equal [ 110_000r ], amounts(report.scenario, @ada.id)

    travel_to Time.utc(2026, 1, 6, 9)
    as_tenant { remove_planning_inputs!(PayBand.find_by(level_id: @e6.level_id)) }
    assert_equal Time.utc(2026, 1, 6, 9), cost.bands_changed_at, "a removed band reprices plans too"
  end

  should "price Today for the year from its base date, with nothing to stand against" do
    report = cost(@plan_id)

    assert_equal [ "run_rate", BASE_ON..Date.new(2026, 12, 31) ], [ report.basis, report.period ]
    assert_equal 243_200r, report.scenario.total.converted
    assert_nil report.baseline
    assert_nil report.difference
  end

  should "count a year with 29 February in it as one full year, and end a year from 29 February on 28 February" do
    plan_id = SecureRandom.uuid_v7
    as_tenant { handler.create_plan(plan_id, name: "Leap", base_on: Date.new(2027, 6, 1)) }
    report = as_tenant { TeamPlanning::Cost.new(context: context_for(@planner), plan: TeamPlanningPlan.find(plan_id), scenario_id: plan_id).call }

    assert_equal Date.new(2027, 6, 1)..Date.new(2028, 5, 31), report.period
    assert_equal [ 366, 1r, 100_000r ], lines(report.scenario, @ada.id).sole.then { [ it.days, it.share, it.amount ] }
    assert_equal Date.new(2028, 2, 29)..Date.new(2029, 2, 28), TeamPlanning::Cost.year_from(Date.new(2028, 2, 29))
  end

  should "price Today's run rate first among every scenario, each scenario still against Today over its own days" do
    half = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, parent_id: @year, relation: "then", name: "Half", ends_on: "2027-06-30")[:scenario_id]
    reports = as_tenant { TeamPlanning::Cost.every_scenario(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id)) }

    assert_equal [ @plan_id, @year, half ], reports.keys
    ada = reports[half].baseline.lines.find { it.seat_id == @ada.id }
    assert_equal [ Date.new(2027, 1, 1)..Date.new(2027, 6, 30), Rational(181, 365) ], [ ada.held, ada.share ]
  end

  context "actual, planned and forecast" do
    setup do
      @moved = operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { unit_id: @payments, allocation: 1 } ])
      open_position(unit_id: @payments, fte: 0.5)
    end

    should "add up to every total exactly, per unit, unit with those below, cost centre and plan" do
      with_kinds(Hiring) do
        operation(Operations::TeamPlanning::SetRule, rule: "test_hiring", value: { per_unit: "1000" })
        report = cost

        assert_equal 2, report.forecast.rows.size
        assert_equal({ "NZD" => 2000r }, report.parts.forecast.native)
        assert_equal 1000r, report.parts.forecast.converted
        assert_equal report.scenario.total.converted + 1000r, report.parts.total.converted
        assert_adds_up report.parts, "plan"
        [ :units, :units_with_below, :cost_centres ].each do |scope|
          keys = [ report.scenario, report.baseline, report.forecast ].flat_map { it.public_send(scope).keys }.uniq
          keys.each { assert_adds_up report.parts(scope, it), "#{scope} #{it}" }
        end
        assert_equal report.parts.total.converted, [ nil, @engineering ].sum { report.parts(:units_with_below, it).total.converted || report.parts(:units, it).total.converted },
                     "no unit and Engineering with those below hold the whole plan"
      end
    end

    should "have no forecast with no forecast kind, and planned the difference from Today in every total" do
      report = cost

      assert_empty report.forecast.rows
      [ [ :total, nil ], [ :units, @engineering ], [ :units, @payments ], [ :units_with_below, @engineering ], [ :cost_centres, "CC-1" ], [ :cost_centres, nil ] ].each do |scope, key|
        parts = scope == :total ? report.parts : report.parts(scope, key)
        scenario, baseline = [ report.scenario, report.baseline ].map { scope == :total ? it.total : it.public_send(scope)[key] }
        assert_equal TeamPlanning::Cost.difference(scenario, baseline), parts.planned, "#{scope} #{key}"
        assert_equal [ {}, 0r ], [ parts.forecast.native, parts.forecast.converted ]
        assert_equal scenario, parts.total
      end
      assert_equal report.difference, TeamPlanning::Cost.plus(report.parts.planned, report.parts.forecast)
    end

    should "keep someone moved as actual in the old unit with a negative planned there, and positive planned in the new" do
      report = cost
      engineering, payments = [ @engineering, @payments ].map { report.parts(:units, it) }

      assert_equal 100_000r + 41_600r, engineering.actual.native["EUR"], "Ada and half of Brook, at the base date"
      assert_equal(-100_000r, engineering.planned.native["EUR"])
      assert_equal 150_000r, payments.planned.native["EUR"], "Ada, and the half-time position"
      assert_equal 50_000r, report.parts.planned.native["EUR"], "the move nets to nothing; only the position is new"
      assert_equal report.parts(:units_with_below, @engineering).planned.native["EUR"], report.parts.planned.native["EUR"]
    end

    should "be all actual for Today's run rate" do
      with_kinds(Hiring) do
        operation(Operations::TeamPlanning::SetRule, scenario_id: @plan_id, rule: "test_hiring", value: { per_unit: "1000" })
        parts = cost(@plan_id).parts

        assert_equal [ cost(@plan_id).scenario.total ] * 2, [ parts.actual, parts.total ]
        assert_equal [ {}, {} ], [ parts.planned.native, parts.forecast.native ]
        assert_empty cost(@plan_id).forecast.rows, "Today has no period, so no step to forecast"
      end
    end
  end

  context "the run rate at the end" do
    should "equal Today's seats priced on the last day when nothing changes and nothing is forecast" do
      at_end = cost.at_end
      parts = cost.at_end_parts

      assert_equal Date.new(2026, 12, 31), at_end.on
      assert_equal 243_200r, at_end.scenario.total.converted, "each seat held on the last day costs its full yearly figure"
      assert_equal at_end.baseline.total, at_end.scenario.total
      assert_equal [ {}, 0r ], [ parts.planned.native.reject { _2.zero? }, parts.planned.converted ]
      assert_equal [ {}, 0r ], [ parts.forecast.native, parts.forecast.converted ]
    end

    should "count a leaver whose last day is the day before the end out, and one who leaves on it in" do
      operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, leaves_on: "2026-12-30")
      assert_equal(-100_000r, cost.at_end_parts.planned.native["EUR"])
      assert_equal [ 0r ], amounts(cost.at_end.scenario, @ada.id).compact

      operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, leaves_on: "2026-12-31")
      assert_equal 0r, cost.at_end_parts.planned.native.fetch("EUR", 0r)
      assert_equal [ 100_000r ], amounts(cost.at_end.scenario, @ada.id)
    end

    should "convert at the rate in force on the last day, so a move in the rate is no planned change" do
      as_tenant { ExchangeRate.create!(from_currency: "NZD", to_currency: "EUR", rate: "0.6", applies_from: "2026-12-01") }
      report = cost

      assert_equal 243_200r, report.scenario.total.converted, "the period still converts at its start"
      assert_equal 255_200r, report.at_end.scenario.total.converted
      assert_equal 0r, report.at_end_parts.planned.converted
    end

    should "convert the forecast at the last day's rate too" do
      as_tenant { ExchangeRate.create!(from_currency: "NZD", to_currency: "EUR", rate: "0.6", applies_from: "2026-12-01") }
      operation(Operations::TeamPlanning::SetRule, rule: "attrition", value: { yearly_rate: "0.1" })
      operation(Operations::TeamPlanning::SetRule, rule: "time_to_hire", value: { days: "90" })
      forecast = cost.at_end.forecast.total

      assert forecast.native.fetch("NZD").negative?
      assert_equal forecast.native.sum { |currency, amount| amount * { "EUR" => 1r, "NZD" => 0.6r }.fetch(currency) }, forecast.converted
    end

    should "skip the run rate at the end for a caller that never reads it" do
      report = as_tenant { TeamPlanning::Cost.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year).call(at_end: false) }

      assert_nil report.at_end
      assert_equal 243_200r, report.scenario.total.converted
    end

    should "add up actual, planned and forecast to the total, and every unit and cost centre to it too" do
      operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { unit_id: @payments, allocation: 1 } ])
      open_position(unit_id: @payments, fte: 0.5)
      operation(Operations::TeamPlanning::SetDeparture, person_id: @dee.id, leaves_on: "2026-06-30")
      operation(Operations::TeamPlanning::SetRule, rule: "attrition", value: { yearly_rate: "0.1" })
      operation(Operations::TeamPlanning::SetRule, rule: "time_to_hire", value: { days: "90" })
      report = cost
      total = report.at_end_parts

      assert total.forecast.converted.negative?, "attrition leaves seats empty on the last day"
      assert_adds_up total, "plan"
      keys = ->(scope) { [ report.at_end.scenario, report.at_end.baseline, report.at_end.forecast ].flat_map { it.public_send(scope).keys }.uniq }
      [ :units, :cost_centres ].each do |scope|
        parts = keys.(scope).map { report.at_end_parts(scope, it) }
        parts.each { assert_adds_up it, scope.to_s }
        assert_equal total.total.converted, parts.sum { it.total.converted }, "#{scope} sum to the total"
      end
    end

    should "have no run rate at the end for Today, which already is one" do
      report = cost(@plan_id)

      assert_nil report.at_end
      assert_nil report.at_end_parts
    end
  end

  context "the forecast frame" do
    should "forecast a row per unit and step with no id, person or position, writing nothing" do
      with_kinds(Hiring) do
        operation(Operations::TeamPlanning::SetRule, unit_id: @payments, rule: "test_hiring", value: { per_unit: "500" })
        log = -> { as_tenant { TeamPlanning::Repository.new.load_plan(@plan_id).log_of(@year).map(&:event_id) } }
        before = log.()
        rows = nil
        assert_no_difference(-> { Rails.configuration.event_store.read.count }) { rows = cost.forecast.rows }

        assert_equal [ [ "test_hiring", @payments, BASE_ON, Date.new(2026, 12, 31), { "NZD" => 500r } ] ],
                     rows.map { it.to_h.values_at(:kind, :unit_id, :starts_on, :ends_on, :cost) }, "the scenario's period is the one step"
        assert_empty TeamPlanning::Forecast::Row.members & %i[id event_id subject_id person_id position_id]
        assert_equal before, log.(), "nothing joins the change list"
      end
    end

    should "leave out of a forecast anyone a planned change in the scenario's chain covers" do
      with_kinds(Leaving) do
        assert_equal 4, cost.forecast.rows.size
        operation(Operations::TeamPlanning::SetDeparture, scenario_id: @plan_id, person_id: @cy.id)
        child = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, parent_id: @year, relation: "then", name: "2027",
                                                                  ends_on: "2027-12-31")[:scenario_id]
        operation(Operations::TeamPlanning::SetDeparture, person_id: @dee.id)

        assert_equal 2, cost(child).forecast.rows.size, "Cy leaves in the baseline and Dee in its parent"
        assert_equal Rational(-2, 10), cost(child).forecast.rows.sum(&:headcount)
      end
    end

    should "only hold forecast kinds among the rule kinds that forecast" do
      with_kinds(Hiring) do
        assert_includes TeamPlanning::RuleKinds.forecasts, Hiring
        assert_equal [ TeamPlanning::RuleKinds::Attrition, TeamPlanning::RuleKinds::TimeToHire, Hiring ], TeamPlanning::RuleKinds.forecasts
        assert_includes TeamPlanning::RuleKinds.all, Hiring
      end
    end
  end
end
