# frozen_string_literal: true

require "test_helper"

class TeamPlanning::FundingTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2025-12-01" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM
  YEAR = { starts_on: "2026-01-01", ends_on: "2026-12-31", origin: "new", head_count: 1 }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    people = OrgGraph::CommandHandler.new(actor: SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @departments, @groups, teams = Array.new(3) { SecureRandom.uuid_v7 }
    @engineering, @payments = Array.new(2) { SecureRandom.uuid_v7 }

    travel_to Time.utc(2025, 12, 15, 9)
    as_tenant do
      @engineer = create(:framework_role, code: "E", name: "Software Engineer")
      @e5 = create(:framework_level, role_id: @engineer.role_id, ordinal: 5, title: "Senior SWE")
      @e6 = create(:framework_level, role_id: @engineer.role_id, ordinal: 6, title: "Staff SWE")

      structure.define_taxonomy([ { level_id: @departments, name: "Department" }, { level_id: @groups, name: "Group" },
                                  { level_id: teams, name: "Team" } ], effective_on: "2025-01-01")
      structure.create_unit(@engineering, "Engineering", level_id: @departments, effective_on: "2025-01-01")
      structure.create_unit(@payments, "Payments", level_id: teams, parent_id: @engineering, effective_on: "2025-01-01")

      @ada, @brook, @cy = %w[Ada Brook Cy].map { create(:person, tenant: @tenant, name: "#{it} Quill") }
      people.record_person(@ada.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0,
                                               country: "Mu", cost_centre: "CC-1")
      people.record_person(@brook.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 0.8,
                                                 country: "Atlantis")
      people.record_person(@cy.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0)
      people.set_membership(@ada.id, @engineering, **ESPALIA, allocation: 1.0)
      people.set_membership(@brook.id, @payments, **ESPALIA, allocation: 1.0)
      people.set_membership(@cy.id, @payments, **ESPALIA, allocation: 1.0)

      ReferenceCurrency.create!(currency: "EUR")
      add_pay_band!(level: @e5, currency: "EUR", period: "year", minimum: 0, midpoint: 100_000, maximum: 200_000)

      @planner = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @plan_id = SecureRandom.uuid_v7
      TeamPlanning::CommandHandler.new(actor: context_for(@planner)).create_plan(@plan_id, name: "Next year", base_on: Date.new(2026, 1, 1))
    end
    @year = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, relation: "then", name: "2026", ends_on: "2026-12-31")[:scenario_id]
  end

  def as_tenant(tenant = @tenant, &) = ActsAsTenant.with_tenant(tenant, &)

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def operation(operation, scenario_id: @year, **params)
    as_tenant { operation.call(context: context_for(@planner), params: { plan_id: @plan_id, scenario_id:, **params }.compact) }
  end

  def open_position(level: @e5, unit_id: @payments, fte: 1, basis: "new", cost_centre: nil, **hiring)
    operation(UndatedSeat, role_id: level.role_id, level_id: level.level_id, unit_id:, fte:, basis:, cost_centre:,
                                                     **hiring)[:position_id]
  end

  def budget(scenario_id = @year)
    as_tenant { TeamPlanning::Budget.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id:).call }
  end

  def priced(position_id) = cost.lines.select { it.position_id == position_id }.map { [ it.held, it.amount.positive? ] }

  def line(**attributes) = as_tenant { BudgetLine.create!(**YEAR, **attributes).id }

  def fill(position_id, person) = operation(Operations::TeamPlanning::SetAssignment, person_id: person.id, placements: [ { position_id:, allocation: 1 } ])

  def funding(scenario_id = @year)
    as_tenant { TeamPlanning::Funding.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id:).call }
  end

  def strictness(**value) = operation(Operations::TeamPlanning::SetRule, rule: "budget_strictness", value:)

  def of(report, position_id) = report.positions.find { it.position.id == position_id }

  def drawn_on(report, position_id) = of(report, position_id).then { [ it.draws.map(&:budget_line_id), it.reason ] }

  def cost
    as_tenant { TeamPlanning::Cost.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year).call.scenario }
  end

  def cost_centre_of(priced, person) = priced.lines.select { it.seat_id == person.id }.map(&:cost_centre).uniq

  def cost_centre_entries(*entries)
    as_tenant { Operations::Tenants::SetPlanningRule.call(context: context_for(@planner), params: { rule: "cost_centre", value: { entries: } }) }
  end

  def assert_cost_centres_add_up(priced)
    assert_equal priced.total.converted, priced.cost_centres.values.sum(&:converted), "the cost centres add up to the total"
  end

  context "a position's cost centre and the cost lines in it" do
    setup do
      cost_centre_entries({ unit_id: @engineering, cost_centre: "Engineering" }, { unit_id: @payments, cost_centre: "Payments" })
      @lines = { "CC-1" => line(cost_centre: "CC-1"), "Engineering" => line(cost_centre: "Engineering"), "Payments" => line(cost_centre: "Payments") }
    end

    should "agree on the entry's cost centre for someone the plan moves into an unlabelled position" do
      seat = open_position
      fill(seat, @ada)
      priced, report = cost, funding

      assert_equal [ "Payments" ], cost_centre_of(priced, @ada), "Ada moves from Engineering to Payments"
      assert_equal "Payments", of(report, seat).cost_centre.cost_centre
      assert_equal [ [ @lines["Payments"] ], nil ], drawn_on(report, seat)
      assert_cost_centres_add_up(priced)
    end

    should "read the entries at a filled position's occupant's country, as their cost line does, and an open new position at none" do
      cost_centre_entries({ unit_id: @payments, cost_centre: "Payments" }, { location: "Mu", cost_centre: "Mu" })
      mu = line(cost_centre: "Mu")
      seat, empty = open_position, open_position
      fill(seat, @ada)
      priced, report = cost, funding

      assert_equal [ "Mu" ], cost_centre_of(priced, @ada), "Ada works in Mu"
      assert_equal "Mu", of(report, seat).cost_centre.cost_centre
      assert_equal [ [ mu ], nil ], drawn_on(report, seat)
      assert_equal "Payments", of(report, empty).cost_centre.cost_centre
    end

    should "keep an untouched occupant's real cost centre for the position" do
      seat = open_position(unit_id: @engineering)
      fill(seat, @ada)
      priced, report = cost, funding

      assert_equal [ "CC-1" ], cost_centre_of(priced, @ada), "Ada stays in Engineering at E5"
      assert_equal [ "CC-1", "person" ], of(report, seat).cost_centre.then { [ it.cost_centre, it.source ] }
      assert_equal [ [ @lines["CC-1"] ], nil ], drawn_on(report, seat)
      assert_cost_centres_add_up(priced)
    end

    should "name nobody outside a scoped plan, and fund someone it brings in from outside by the entries" do
      operation(Operations::TeamPlanning::SetPlanScope, unit_ids: [ @payments ])
      seat = open_position
      report = funding
      assert_not_includes report.map.people.map(&:id), @ada.id, "Ada sits in Engineering, outside the scope"
      assert_equal [ "Payments", "rule" ], of(report, seat).cost_centre.then { [ it.cost_centre, it.source ] }

      fill(seat, @ada)
      assert_equal [ "Payments" ], cost_centre_of(cost, @ada), "Today holds Ada outside, so the plan moved her"
      assert_equal "Payments", of(funding, seat).cost_centre.cost_centre
      assert_equal [ [ @lines["Payments"] ], nil ], drawn_on(funding, seat)
    end

    should "count a team the plan moves under another unit as a change for the people in it" do
      sales, eve = SecureRandom.uuid_v7, create(:person, tenant: @tenant, name: "Eve Quill")
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM).create_unit(sales, "Sales", level_id: @departments, effective_on: "2025-01-01")
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        people.record_person(eve.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0, cost_centre: "CC-2")
        people.set_membership(eve.id, @payments, **ESPALIA, allocation: 1.0)
      end
      cost_centre_entries({ unit_id: @payments, cost_centre: "Payments" }, { unit_id: sales, cost_centre: "Sales" })
      assert_equal [ "CC-2" ], cost_centre_of(cost, eve), "Eve keeps her own while Payments sits in Engineering"

      operation(Operations::TeamPlanning::SetUnit, unit_id: @payments, parent_id: sales)
      assert_equal [ "Sales" ], cost_centre_of(cost, eve), "her team now sits under Sales, though her own unit is the same"
    end

    should "count a layer the plan inserts above a team as a change, someone no entry matches keeping their own" do
      eve = create(:person, tenant: @tenant, name: "Eve Quill")
      as_tenant do
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        people.record_person(eve.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0, cost_centre: "CC-2")
        people.set_membership(eve.id, @payments, **ESPALIA, allocation: 1.0)
      end
      platform = operation(Operations::TeamPlanning::SetUnit, name: "Platform", level_id: @groups, parent_id: @engineering)[:unit_id]
      operation(Operations::TeamPlanning::SetUnit, unit_id: @payments, parent_id: platform)

      cost_centre_entries({ location: "Atlantis", cost_centre: "Atlantis" })
      assert_equal [ "CC-2" ], cost_centre_of(cost, eve), "no entry matches Eve, so her own is the fallback"

      cost_centre_entries({ unit_id: @engineering, cost_centre: "Engineering" })
      assert_equal [ "Engineering" ], cost_centre_of(cost, eve), "the entries decide her once a layer sits above her team"
    end

    should "fund a half-filled position from its untouched occupant, while a moved one's cost line follows the entries" do
      eve = create(:person, tenant: @tenant, name: "Eve Quill")
      as_tenant do
        people = OrgGraph::CommandHandler.new(actor: SYSTEM)
        people.record_person(eve.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte: 1.0, cost_centre: "CC-2")
        people.set_membership(eve.id, @payments, **ESPALIA, allocation: 1.0)
      end
      seat = open_position(unit_id: @engineering)
      operation(Operations::TeamPlanning::SetAssignment, person_id: eve.id, placements: [ { position_id: seat, allocation: 0.6 } ])
      operation(Operations::TeamPlanning::SetAssignment, person_id: @ada.id, placements: [ { position_id: seat, allocation: 0.4 } ])
      priced, report = cost, funding

      assert_equal [ "Engineering" ], cost_centre_of(priced, eve), "Eve moves from Payments to Engineering"
      assert_equal [ "CC-1" ], cost_centre_of(priced, @ada), "Ada stays, at a smaller share than Eve"
      assert_equal "CC-1", of(report, seat).cost_centre.cost_centre, "the position is funded as it is today"
      assert_equal [ [ @lines["CC-1"] ], nil ], drawn_on(report, seat)
      assert_cost_centres_add_up(priced)
    end
  end

  def located(report, position_id) = of(report, position_id).then { [ it.location, it.location_source ] }

  def assert_cost_centre_agrees(report, position_id, seat_id = position_id)
    priced = cost.lines.select { it.position_id == position_id && it.seat_id == seat_id }.map(&:cost_centre).uniq
    assert_equal [ of(report, position_id).cost_centre.cost_centre ], priced, "the cost read and the funding read agree"
  end

  context "the country a backfill matches on" do
    setup do
      cost_centre_entries({ unit_id: @payments, cost_centre: "Payments" }, { location: "Mu", cost_centre: "Mu" })
      @mu = line(cost_centre: "Mu", location: "Mu")
      @seat = open_position(basis: "backfill")
      operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: @seat, leaves_on: "2026-06-30")
    end

    should "match on its leaver's country while it stands open, and read the cost centre entries there too" do
      report = funding

      assert_equal [ "Mu", "leaver" ], located(report, @seat)
      assert_equal "Mu", of(report, @seat).cost_centre.cost_centre
      assert_equal [ [ @mu ], nil ], drawn_on(report, @seat)
      assert_cost_centre_agrees(report, @seat)
    end

    should "price it, fund it and give it a cost centre at the one location, its leaver's, for it and a placeholder hired into it" do
      as_tenant { add_pay_band!(level: @e5, location: "Mu", currency: "NZD", period: "year", minimum: 0, midpoint: 150_000, maximum: 300_000) }
      placeholder = hire(@seat)
      report = funding
      priced = cost.lines.select { it.position_id == @seat }

      assert_equal [ "Mu", "leaver" ], located(report, @seat)
      assert_equal [ [ placeholder, "Mu", "NZD" ] ], priced.map { [ it.seat_id, it.band.location, it.currency ] }.uniq
      assert_equal [ [ @mu ], nil ], drawn_on(report, @seat)
      assert_cost_centre_agrees(report, @seat, placeholder)
    end

    should "keep its leaver's country while only a placeholder hire holds it" do
      placeholder = hire(@seat)
      report = funding

      assert_equal [ "Mu", "leaver" ], located(report, @seat)
      assert_equal [ [ @mu ], nil ], drawn_on(report, @seat)
      assert_cost_centre_agrees(report, @seat, placeholder)
    end

    should "take the country of the leaver with the largest FTE when several leave it" do
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM).change_employment(@ada.id, fte: 0.5, employment_type: "part_time", **ESPALIA)
      end
      operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: @seat, leaves_on: "2026-06-30")

      assert_equal [ "Atlantis", "leaver" ], located(funding, @seat), "Ada leaves first at 0.5 FTE in Mu, Brook after her at 0.8 in Atlantis"
    end

    should "rank a leaver by the FTE the plan gives them" do
      operation(Operations::TeamPlanning::SetPlanValue, person_id: @ada.id, field: "fte", value: "0.3")
      operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: @seat, leaves_on: "2026-06-30")

      assert_equal [ "Atlantis", "leaver" ], located(funding, @seat), "the plan puts Ada at 0.3 FTE, below Brook's 0.8"
    end

    should "take the country of a person in post, the leaver's no longer counting" do
      fill(@seat, @brook)
      report = funding

      assert_equal [ "Atlantis", "occupant" ], located(report, @seat)
      assert_not_equal "Mu", of(report, @seat).cost_centre.cost_centre
      assert_not_includes of(report, @seat).draws.map(&:budget_line_id), @mu
      assert_cost_centre_agrees(report, @seat, @brook.id)
    end

    should "match on no country when the person in post has none, as their cost line reads the entries at none" do
      fill(@seat, @cy)
      report = funding

      assert_equal [ nil, nil ], located(report, @seat)
      assert_equal [ [], "no_line" ], drawn_on(report, @seat)
      assert_cost_centre_agrees(report, @seat, @cy.id)
    end

    should "match on no country when it has no leaver, or a leaver with none" do
      unled = open_position(basis: "backfill")
      blank = open_position(basis: "backfill")
      operation(Operations::TeamPlanning::SetDeparture, person_id: @cy.id, position_id: blank, leaves_on: "2026-06-30")
      report = funding

      [ unled, blank ].each do |seat|
        assert_equal [ nil, nil ], located(report, seat)
        assert_equal "Payments", of(report, seat).cost_centre.cost_centre
        assert_equal [ [], "no_line" ], drawn_on(report, seat)
        assert_cost_centre_agrees(report, seat)
      end
    end

    should "keep a forgotten leaver's country" do
      as_tenant { @ada.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }
      report = funding

      assert_equal [ "Mu", "leaver" ], located(report, @seat)
      assert_equal [ [ @mu ], nil ], drawn_on(report, @seat)
    end

    should "find no line once the scenario cuts its line, and leave a pin on the cut line drawing nothing" do
      pinned = open_position(basis: "backfill")
      operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: pinned, leaves_on: "2026-06-30")
      operation(Operations::TeamPlanning::SetPositionFunding, position_id: pinned, draws: [ { budget_line_id: @mu } ])
      operation(Operations::TeamPlanning::CutBudgetLine, budget_line_id: @mu)
      report = funding

      assert_equal [ [], "no_line" ], drawn_on(report, @seat)
      assert_equal [ [ @mu ], "line_gone" ], drawn_on(report, pinned)
      assert_equal [ "Atlantis", "leaver" ], located(report, pinned)
    end

    should "add funded and unfunded up to the total, and list a line's backfills after its filled seats and before its open ones" do
      wide = line(head_count: 5)
      filled, open = open_position, open_position
      fill(filled, @cy)
      operation(Operations::TeamPlanning::CutBudgetLine, budget_line_id: @mu)
      report = funding

      assert_equal report.total, TeamPlanning::Funding::Count.new(positions: report.funded.positions + report.unfunded.positions,
                                                                  fte: report.funded.fte + report.unfunded.fte)
      assert_equal [ filled, @seat, open ], report.by_line.fetch(wide).map { |funded, _| funded.position.id }
    end

    should "draw on the line on its leaver's country before a wider one that states no location" do
      line(head_count: 5)

      assert_equal [ [ @mu ], nil ], drawn_on(funding, @seat)
    end
  end

  should "draw on a line with the position's cost centre before any line with none, however much more that one states" do
    platform = line(cost_centre: "Platform")
    line(role_id: @engineer.role_id, level_id: @e5.level_id, location: "Atlantis")
    seat = open_position(cost_centre: "Platform")
    fill(seat, @brook)

    assert_equal [ [ platform ], nil ], drawn_on(funding, seat)
  end

  should "match a line with no cost centre to any position, and prefer the one stating more of role, level and location" do
    any = line
    role = line(role_id: @engineer.role_id)
    role_and_level = line(role_id: @engineer.role_id, level_id: @e5.level_id)
    seat = open_position(cost_centre: "Platform")
    staff = open_position(level: @e6)

    assert_equal [ [ role_and_level ], nil ], drawn_on(funding, seat)
    assert_equal [ [ role ], nil ], drawn_on(funding, staff), "the E5 line doesn't match a Staff position"
    assert_includes of(funding, staff).matching_ids, role
    assert_not_includes of(funding, staff).matching_ids, any, "only the most specific tie is named"
  end

  should "leave a position matching two lines equally well unfunded, naming both and picking neither" do
    tied = [ line(role_id: @engineer.role_id), line(level_id: @e5.level_id) ].sort
    seat = open_position
    report = funding

    assert_equal [ [], "ambiguous" ], drawn_on(report, seat)
    assert_equal tied, of(report, seat).matching_ids
    assert_not of(report, seat).funded?
  end

  should "place a backfill where its leaver was, in the scenarios after the one they leave in" do
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: seat, leaves_on: "2026-06-30")
    following = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, parent_id: @year, relation: "then", name: "2027",
                                                                   ends_on: "2027-12-31")[:scenario_id]
    atlantis = as_tenant { BudgetLine.create!(**YEAR, starts_on: "2027-01-01", ends_on: "2027-12-31", location: "Atlantis").id }

    assert_equal [ [ atlantis ], nil ], drawn_on(funding(following), seat)
  end

  should "leave a position no line matches unfunded: another cost centre, role, level or location" do
    line(cost_centre: "Elsewhere")
    line(role_id: SecureRandom.uuid_v7)
    line(level_id: @e6.level_id)
    line(location: "Mu")
    seat = open_position(cost_centre: "Platform")
    fill(seat, @brook)

    assert_equal [ [], "no_line" ], drawn_on(funding, seat), "Brook is in Atlantis, not Mu"
  end

  should "let a dimension the strictness rule frees stop blocking a line, and record where the line differs" do
    elsewhere = line(cost_centre: "Elsewhere")
    seat = open_position(cost_centre: "Platform")
    assert_equal [ [], "no_line" ], drawn_on(funding, seat), "position control holds the cost centre"

    strictness(match: %w[role level location], limit: "money", scope: "organisation")
    draw = of(funding, seat).draws.sole
    assert_equal [ elsewhere, %w[cost_centre], [] ], [ draw.budget_line_id, draw.differs_on, draw.variance ]
  end

  should "under an envelope, prefer the line whose stated dimensions agree" do
    staff_line = line(role_id: SecureRandom.uuid_v7, level_id: @e6.level_id)
    line(role_id: SecureRandom.uuid_v7)
    level = line(level_id: @e5.level_id, location: "Mu")
    seat = open_position
    staff = open_position(level: @e6)
    strictness(preset: "envelope")

    report = funding
    assert_equal [ [ level ], nil ], drawn_on(report, seat), "it agrees on level, though Mu is not where the seat is"
    assert_equal %w[location], of(report, seat).draws.sole.differs_on
    assert_equal [ [ staff_line ], nil ], drawn_on(report, staff), "it agrees on level, though its role differs"
    assert_equal [ %w[role], [] ], of(report, staff).draws.sole.then { [ it.differs_on, it.variance ] }
  end

  should "under an envelope, prefer the line that differs on fewer dimensions when none agrees" do
    line(role_id: SecureRandom.uuid_v7, level_id: @e6.level_id)
    other_role = line(role_id: SecureRandom.uuid_v7)
    seat = open_position
    strictness(preset: "envelope")

    assert_equal [ [ other_role ], nil ], drawn_on(funding, seat)
  end

  should "match and rank exactly as before under the default" do
    platform = line(cost_centre: "Platform")
    role_and_level = line(role_id: @engineer.role_id, level_id: @e5.level_id)
    seat = open_position(cost_centre: "Platform")
    loose = open_position(level: @e6, cost_centre: "Elsewhere")

    report = funding
    assert_equal "position_control", TeamPlanning::RuleKinds::BudgetStrictness.preset_of(report.strictness)
    assert_equal [ [ platform ], nil ], drawn_on(report, seat)
    assert_equal [ [], "no_line" ], drawn_on(report, loose)
    assert_not_includes report.positions.flat_map(&:matching_ids), role_and_level
    assert report.positions.flat_map(&:draws).all? { it.differs_on.empty? }
  end

  should "match a location on the country of the person in post, else of the leaver a backfill replaces, ignoring case and spacing" do
    atlantis = line(location: " atlantis ")
    filled = open_position
    fill(filled, @brook)
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: seat, leaves_on: "2026-06-30")

    report = funding
    assert_equal [ [ atlantis ], nil ], drawn_on(report, filled)
    assert_equal [ [], "no_line" ], drawn_on(report, seat), "Ada is in Mu"
    assert_equal "Mu", of(report, seat).location
  end

  should "match only a line whose period overlaps the days the position is held" do
    first_half = line(starts_on: "2026-01-01", ends_on: "2026-06-30")
    line(starts_on: "2027-01-01", ends_on: "2027-12-31")
    held_all_year = open_position
    from_july = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: from_july, leaves_on: "2026-06-30")

    report = funding
    assert_equal [ [ first_half ], nil ], drawn_on(report, held_all_year)
    assert_equal Date.new(2026, 7, 1), of(report, from_july).starts_on
    assert_equal [ [], "no_line" ], drawn_on(report, from_july)
  end

  should "leave out a backfill whose leaver goes after the months an open step shows, as it costs nothing in them" do
    seat = open_position(basis: "backfill")
    open_step = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, parent_id: @year, relation: "then", name: "2027 on")[:scenario_id]
    operation(Operations::TeamPlanning::SetDeparture, scenario_id: open_step, person_id: @cy.id, position_id: seat, leaves_on: "2028-03-31")
    budget_line = line(starts_on: "2027-01-01", ends_on: "2027-12-31")

    report = funding(open_step)
    assert_equal Date.new(2027, 12, 31), report.period.end
    assert_nil of(report, seat)
    assert_equal [ 0, 0 ], [ report.total.positions, report.total.fte ]

    budget = as_tenant { TeamPlanning::Budget.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: open_step).call }
    cost = as_tenant { TeamPlanning::Cost.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: open_step).call }
    assert_equal [ [ nil, 0 ] ], cost.scenario.lines.select { it.position_id == seat }.map { [ it.held, it.amount ] },
                 "the cost read holds it no day and prices it at nothing"
    assert_equal({}, budget.lines.find { it.line.id == budget_line }.funded)
    assert_equal [ 0, 0 ], [ budget.totals.funded_heads.positions, budget.totals.unfunded_heads.positions ]
    assert_equal [ 0, 0 ], [ budget.totals.funded_heads.fte, budget.totals.unfunded_heads.fte ]
  end

  should "hold a backfill from the period's start when a leaver has no date or leaves part of it open, as the cost read does" do
    undated, part_open = Array.new(2) { open_position(basis: "backfill") }
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: undated, leaves_on: "2026-06-30")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @cy.id, position_id: undated)
    operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: part_open, leaves_on: "2026-06-30")

    report = funding
    assert_equal Date.new(2026, 1, 1), of(report, undated).starts_on, "Cy, with no date, opens it all step"
    assert_equal Date.new(2026, 1, 1), of(report, part_open).starts_on, "Brook opens 0.8 of it; the rest is held all step"
  end

  should "take an open seat's head from its target start, and none in a period it starts after, as the cost read prices it" do
    line
    april = open_position(target_start: "2026-04-01")
    next_year = open_position(target_start: "2027-02-01")

    report = funding
    assert_equal Date.new(2026, 4, 1), of(report, april).starts_on
    assert_nil of(report, next_year), "it takes no head in 2026"
    assert_equal [ 1, 1 ], [ budget.totals.funded_heads.positions, budget.totals.funded_heads.fte ]
    assert_equal [ [ Date.new(2026, 4, 1)..Date.new(2026, 12, 31), true ] ], priced(april)
    assert_equal [ [ nil, false ] ], priced(next_year)
  end

  should "keep the head of a seat on hold, though the cost read prices nothing for it" do
    budget_line = line
    held = open_position(hiring_status: "on_hold", target_start: "2026-03-01")

    report = funding
    assert_equal Date.new(2026, 3, 1), of(report, held).starts_on
    assert_predicate of(report, held), :funded?
    assert_equal [ 1, 1 ], [ budget.totals.funded_heads.positions, budget.totals.funded_heads.fte ]
    assert_equal [ [ nil, false ] ], priced(held), "on hold, it is never priced"
    assert_equal({}, budget.lines.find { it.line.id == budget_line }.funded, "so it draws no money")
  end

  def hire(position_id, fte: 1)
    operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte:)[:placeholder_id].tap do
      operation(Operations::TeamPlanning::SetAssignment, person_id: it, placements: [ { position_id:, allocation: 1 } ])
    end
  end

  should "take a seat's head from the period's start once a person is in post, whatever its target start" do
    line
    seat = open_position(target_start: "2026-07-01")
    fill(seat, @cy)

    assert_equal Date.new(2026, 1, 1), of(funding, seat).starts_on
  end

  should "take the head of a seat only a placeholder holds from its target start, as an open seat's" do
    line
    july = open_position(target_start: "2026-07-01")
    next_year = open_position(target_start: "2027-02-01")
    [ july, next_year ].each { hire(it) }

    report = funding
    assert_equal Date.new(2026, 7, 1), of(report, july).starts_on, "the head counts from the target start, not 1 Jan"
    assert_nil of(report, next_year), "it takes no head in 2026"
  end

  should "take a seat's head from the period's start when a person shares it with a placeholder" do
    line
    seat = open_position(target_start: "2026-07-01")
    fill(seat, @brook)
    hire(seat, fte: 0.2)

    assert_equal Date.new(2026, 1, 1), of(funding, seat).starts_on, "Brook's 0.8 is in use from the start"
  end

  should "keep the head of a seat on hold from its target start, though the placeholder in it never starts" do
    line
    held = open_position(hiring_status: "on_hold", target_start: "2026-03-01")
    hire(held)

    report = funding
    assert_equal Date.new(2026, 3, 1), of(report, held).starts_on
    assert_predicate of(report, held), :funded?
    assert_equal [ [ nil, false ] ], priced(held).uniq, "on hold, neither the seat nor the hire is priced"
  end

  should "take a backfill's head from its target start when that falls after its leaver goes" do
    seat = open_position(basis: "backfill", target_start: "2026-09-01")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @cy.id, position_id: seat, leaves_on: "2026-06-30")

    assert_equal Date.new(2026, 9, 1), of(funding, seat).starts_on
  end

  should "list a line's positions filled first, then backfills, then other open ones, each by the day it is first held" do
    budget = line
    open_later, open_sooner = Array.new(2) { open_position }.sort.reverse
    late_backfill, early_backfill = Array.new(2) { open_position(basis: "backfill") }
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: late_backfill, leaves_on: "2026-09-30")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @brook.id, position_id: early_backfill, leaves_on: "2026-03-31")
    filled = open_position
    fill(filled, @cy)

    drawn = funding.by_line.fetch(budget).map(&:first)
    assert_equal [ filled, early_backfill, late_backfill, open_sooner, open_later ], drawn.map { it.position.id }
    assert_equal %w[filled backfill backfill open open], drawn.map(&:draw_reason)
  end

  should "list a seat only a placeholder holds with the open seats, and one a person shares with a placeholder as filled" do
    budget = line
    hired, open = [ open_position, open_position ].tap { hire(it.first) }
    backfill = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @ada.id, position_id: backfill, leaves_on: "2026-03-31")
    shared = open_position
    fill(shared, @brook)
    hire(shared, fte: 0.2)

    drawn = funding.by_line.fetch(budget).map(&:first)
    assert_equal [ shared, backfill, *[ hired, open ].sort ], drawn.map { it.position.id }
    assert_equal %w[filled backfill open open], drawn.map(&:draw_reason)
  end

  should "list a seat a placeholder holds in place of a leaver as a backfill" do
    line
    seat = open_position(basis: "backfill")
    operation(Operations::TeamPlanning::SetDeparture, person_id: @cy.id, position_id: seat, leaves_on: "2026-03-31")
    hire(seat)

    assert_equal "backfill", of(funding, seat).draw_reason
  end

  should "move no funded, unfunded or over figure when a seat only a placeholder holds draws as open" do
    line
    [ open_position, open_position(fte: 0.5) ].each { hire(it) }
    open_position(basis: "backfill")
    open_position(level: @e6)
    figures = lambda do
      report, by_line = budget, funding.by_line
      [ report.totals, report.lines.map { [ it.funded_heads, it.remaining_head_count, it.over ] }, report.cost_centres, report.units,
        by_line.transform_values { |drawn| drawn.map { |funded, draw| [ funded.position.id, funded.funded?, draw.share ] }.sort } ]
    end
    as_filled = TeamPlanning::Funding.method(:new)
    as_before = ->(**reads) { as_filled.(**reads).tap { it.define_singleton_method(:draw_reason) { |_| "filled" } } }

    before = TeamPlanning::Funding.stub(:new, as_before) { figures.() }
    assert_equal %w[filled], TeamPlanning::Funding.stub(:new, as_before) { funding.by_line.values.flatten(1).map { it.first.draw_reason }.uniq }
    assert_includes funding.by_line.values.flatten(1).map { it.first.draw_reason }, "open"
    assert before.second.sole.last&.heads, "the line has more FTE than heads, so the order would matter if it allocated any"
    assert_equal before, figures.()
  end

  should "let a set funding win over the derived line, and fund nothing from a line the scenario has cut" do
    derived = line(role_id: @engineer.role_id)
    other = line(cost_centre: "Elsewhere")
    seat = open_position(fte: 0.5)
    operation(Operations::TeamPlanning::SetPositionFunding, position_id: seat,
                                                            draws: [ { budget_line_id: other, share: "0.75" }, { budget_line_id: derived, share: "0.25" } ])

    report = funding
    assert_equal [ [ other, derived ], nil ], drawn_on(report, seat)
    assert_equal "set", of(report, seat).source
    assert_equal [ 0.375r ], report.by_line.fetch(other).map { |funded, draw| funded.fte * draw.share }

    operation(Operations::TeamPlanning::CutBudgetLine, budget_line_id: other)
    report = funding
    assert_equal "line_gone", of(report, seat).reason
    assert_equal [ 0.125r, 0, 0.375r ], [ report.funded.fte, report.funded.positions, report.unfunded.fte ]
    assert_not report.by_line.key?(other)
  end

  should "always add funded and unfunded up to the positions and FTE the cost read sees" do
    line(role_id: @engineer.role_id, level_id: @e5.level_id)
    line(cost_centre: "Platform")
    open_position(fte: 0.5)
    open_position(level: @e6, fte: 0.8)
    open_position(cost_centre: "Platform")
    filled = open_position
    fill(filled, @cy)
    split = open_position(fte: 0.6)
    operation(Operations::TeamPlanning::SetPositionFunding, position_id: split, draws: [ { budget_line_id: line, share: "0.5" },
                                                                                        { budget_line_id: line, share: "0.5" } ])

    positions = as_tenant { TeamPlanning::Cost.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), scenario_id: @year).call }
                  .scenario.map.positions
    report = funding
    assert_equal [ positions.size, positions.sum(0r) { Rational(it.fte.to_s) } ], [ report.total.positions, report.total.fte ]
    assert_equal report.total, TeamPlanning::Funding::Count.new(positions: report.funded.positions + report.unfunded.positions,
                                                                fte: report.funded.fte + report.unfunded.fte)
    assert report.unfunded.positions.positive?, "the Staff position matches no line"
  end

  should "compare every dimension budget_strictness names, in its order" do
    assert_equal TeamPlanning::RuleKinds::BudgetStrictness::DIMENSIONS, TeamPlanning::Funding::MATCHED.keys
  end

  should "refuse the baseline, which has no period, and a scenario the plan doesn't have" do
    assert_raises(TeamPlanning::Error, match: /baseline has no period/) { funding(@plan_id) }
    assert_raises(TeamPlanning::Error, match: /No such scenario/) { funding(SecureRandom.uuid_v7) }
  end
end
