# frozen_string_literal: true

require "test_helper"

# An open seat with no target start is forecast to fill time_to_hire days after
# it opens ([#458](https://github.com/espaliahq/espalia/issues/458)). Cost loses
# the empty days; headcount and capacity lose the seat only when it fills after
# the step's last day.
class Operations::TeamPlanning::HiringLagTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @unit_id = SecureRandom.uuid_v7

    travel_to Time.utc(2026, 2, 1, 9)
    ActsAsTenant.with_tenant(@tenant) do
      @engineer = create(:framework_role, code: "E")
      @e5 = create(:framework_level, role_id: @engineer.role_id, ordinal: 5)
      add_pay_band!(level: @e5, currency: "EUR", period: "year", minimum: 0, midpoint: 73_000, maximum: 200_000)
      squads = SecureRandom.uuid_v7
      structure.define_taxonomy([ { level_id: squads, name: "Squad" } ], effective_on: "2026-01-01")
      structure.create_unit(@unit_id, "Payments", level_id: squads, effective_on: "2026-01-01")
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
    end
    @plan_id = call(Operations::TeamPlanning::CreatePlan, name: "Next year", base_on: "2026-03-02")[:plan_id]
    call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id: @plan_id, rule: "capacity_model",
                                            value: { roles: { @engineer.role_id => { model: "per_fte" } } })
    @q2 = fork(relation: "then", name: "Q2", ends_on: "2026-06-30")
    @q3 = fork(parent_id: @q2, relation: "then", name: "Q3", ends_on: "2026-09-30")
  end

  def call(operation, as: @admin, **params)
    ActsAsTenant.with_tenant(@tenant) do
      operation.call(context: AuthorizationContext.new(user: as.user, tenant_user: as, person: as.person), params:)
    end
  end

  def fork(**params) = call(Operations::TeamPlanning::ForkScenario, plan_id: @plan_id, **params)[:scenario_id]

  def open_position(**hiring)
    call(UndatedSeat, plan_id: @plan_id, scenario_id: @q2, role_id: @engineer.role_id,
                                                level_id: @e5.level_id, unit_id: @unit_id, fte: 1, basis: "new", **hiring)[:position_id]
  end

  def lags(scenario_id)
    call(Operations::TeamPlanning::Forecast, plan_id: @plan_id, scenario_id:)[:rows].select { it[:kind] == "time_to_hire" }
                                                                                     .map { it.slice(:unit_id, :headcount, :cost, :capacity) }
  end

  # Every native figure of one part, wherever the cost report shows it.
  def parts(report, part)
    found = []
    walk = lambda do |node|
      case node
      when Hash
        found << node[part][:native] if node[part].is_a?(Hash) && node[part].key?(:native)
        node.each_value { walk.(it) }
      when Array then node.each { walk.(it) }
      end
    end
    walk.(report)
    found
  end

  def hire(fte:, name:)
    ActsAsTenant.with_tenant(@tenant) do
      person = create(:person, tenant: @tenant, name:)
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people.record_person(person.id, provider: "espalia", effective_on: "2026-01-01", employment_status: "employed", fte:)
      people.set_membership(person.id, @unit_id, provider: "espalia", effective_on: "2026-01-01", allocation: 1.0, role: "E")
      person
    end
  end

  def depart(person, leaves_on:)
    call(Operations::TeamPlanning::SetDeparture, plan_id: @plan_id, scenario_id: @q2, person_id: person.id, position_id: @seat, leaves_on:)
  end

  # Each open part of each seat: its FTE, the day it opens and the day it is forecast to fill.
  def openings(scenario_id)
    ActsAsTenant.with_tenant(@tenant) do
      context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
      map = TeamPlanning::Resolution.new(context:, plan: TeamPlanningPlan.find(@plan_id), scenario_id:).structure
      TeamPlanning::SeatStart.openings(map).map { |_, fte, start| [ fte, start.planned.iso8601, start.forecast(time_to_hire: 90, today: Tenant.today).iso8601 ] }.sort_by(&:second)
    end
  end

  def budget(as: @admin, scenario_id: @q2) = call(Operations::TeamPlanning::Budget, as:, plan_id: @plan_id, scenario_id:)

  def natives(figure) = figure[:native].transform_values(&:to_r).reject { |_, amount| amount.zero? }

  def time_to_hire(days, scenario_id: @plan_id)
    call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id:, rule: "time_to_hire", value: { days: days.to_s })
  end

  should "cost the 90 days an undated seat stays empty, and keep it in headcount and capacity once it fills inside the step" do
    open_position

    assert_equal [ { unit_id: @unit_id, headcount: "0", cost: { "EUR" => "-18000" }, capacity: {} } ], lags(@q2)
    assert_empty lags(@q3), "the seat filled on 31 May"
  end

  should "take the seat out of headcount and capacity in a step it fills after, and carry the rest into the next" do
    open_position
    time_to_hire(200)

    assert_equal [ { unit_id: @unit_id, headcount: "-1", cost: { "EUR" => "-24200" }, capacity: { "per_fte" => "-1" } } ], lags(@q2)
    assert_equal [ { unit_id: @unit_id, headcount: "0", cost: { "EUR" => "-15800" }, capacity: {} } ], lags(@q3),
                 "1 July to 17 September, filling on the 18th"
  end

  should "never forecast the seat as filled before today, once the base date is further back than the time to hire" do
    open_position
    travel_back
    travel_to Time.utc(2026, 8, 1, 9)

    assert_equal [ { unit_id: @unit_id, headcount: "-1", cost: { "EUR" => "-24200" }, capacity: { "per_fte" => "-1" } } ], lags(@q2),
                 "still open after Q2, so empty all 121 days"
    assert_equal [ { unit_id: @unit_id, headcount: "0", cost: { "EUR" => "-6200" }, capacity: {} } ], lags(@q3),
                 "1 to 31 July, filling today, not on 31 May"
  end

  should "hold an archived plan's forecast to the day it was archived" do
    open_position
    call(Operations::TeamPlanning::ArchivePlan, plan_id: @plan_id)
    travel_back
    travel_to Time.utc(2026, 8, 1, 9)

    assert_equal [ { unit_id: @unit_id, headcount: "0", cost: { "EUR" => "-18000" }, capacity: {} } ], lags(@q2)
  end

  should "hold a closed step's forecast still as the clock moves on" do
    open_position
    travel_back
    travel_to Time.utc(2026, 7, 2, 9)
    call(Operations::TeamPlanning::CloseStep, plan_id: @plan_id, scenario_id: @q2)
    closed = lags(@q2)
    travel_back
    travel_to Time.utc(2026, 8, 1, 9)

    assert_equal [ { unit_id: @unit_id, headcount: "-1", cost: { "EUR" => "-24200" }, capacity: { "per_fte" => "-1" } } ], closed
    assert_equal closed, lags(@q2)
  end

  should "file the lag under the seat's cost centre in cost and capacity alike" do
    open_position(cost_centre: "Growth")
    time_to_hire(200)

    assert_equal [ [ "Growth", "-1", { "EUR" => "-24200" }, { "per_fte" => "-1" } ] ],
                 call(Operations::TeamPlanning::Forecast, plan_id: @plan_id, scenario_id: @q2)[:rows]
                   .select { it[:kind] == "time_to_hire" }.map { it.values_at(:cost_centre, :headcount, :cost, :capacity) }
  end

  should "leave a seat with a target start, or on hold, to its own dates" do
    open_position(target_start: "2026-04-01")
    open_position(hiring_status: "on_hold", target_start: "2026-05-01")

    assert_empty lags(@q2)
  end

  should "read the lag at the seat's unit" do
    open_position
    time_to_hire(200)
    call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id: @plan_id, unit_id: @unit_id, rule: "time_to_hire", value: { days: "0" })

    assert_empty lags(@q2)
  end

  context "a backfill whose leavers went in an earlier step" do
    setup do
      @leavers = Array.new(2) { |n| hire(fte: 0.5, name: "Leaver #{n}") }
      @seat = call(UndatedSeat, plan_id: @plan_id, scenario_id: @plan_id, role_id: @engineer.role_id,
                                                          level_id: @e5.level_id, unit_id: @unit_id, fte: 1, basis: "backfill")[:position_id]
    end

    should "open the half vacant since the base date then, and the leaver's half the day after they went" do
      depart(@leavers.first, leaves_on: "2026-05-15")

      assert_equal [ [ 1/2r, "2026-03-02", "2026-05-31" ], [ 1/2r, "2026-05-16", "2026-08-14" ] ], openings(@q3)
      assert_equal [ { unit_id: @unit_id, headcount: "0", cost: { "EUR" => "-4400" }, capacity: {} } ], lags(@q3),
                   "half of 1 July to 13 August; the vacant half filled on 31 May"
    end

    should "open each leaver's share on the day after they went" do
      depart(@leavers.first, leaves_on: "2026-04-15")
      depart(@leavers.last, leaves_on: "2026-05-15")

      assert_equal [ [ 1/2r, "2026-04-16", "2026-07-15" ], [ 1/2r, "2026-05-16", "2026-08-14" ] ], openings(@q3)
      assert_equal [ { unit_id: @unit_id, headcount: "0", cost: { "EUR" => "-5800" }, capacity: {} } ], lags(@q3),
                   "half of 1 to 14 July, and half of 1 July to 13 August"
    end

    should "book each half on its own seat when both leavers go the same day" do
      @leavers.each { depart(it, leaves_on: "2026-04-15") }
      report = budget

      assert_equal [ [ 1/2r, "2026-04-16", "2026-07-15" ] ] * 2, openings(@q2)
      assert_equal [ {}, {}, {} ], %i[funded unfunded unbooked].map { natives(report[:total][it]) },
                   "both halves stay empty all Q2, so each lag takes its own half whole"
    end
  end

  should "give back today's figures exactly when the tenant sets time_to_hire to 0" do
    open_position
    lagging = call(Operations::TeamPlanning::Cost, plan_id: @plan_id, scenario_id: @q2)
    call(Operations::Tenants::SetPlanningRule, rule: "time_to_hire", value: { days: "0" })
    report = call(Operations::TeamPlanning::Cost, plan_id: @plan_id, scenario_id: @q2)

    assert_empty lags(@q2)
    assert_empty lags(@q3)
    assert_equal [ {} ], parts(report, :forecast).uniq, "no forecast anywhere"
    assert_equal parts(lagging, :planned), parts(report, :planned)
    assert_equal parts(report, :planned), parts(report, :scenario), "the total is the plan itself"
  end

  should "leave no unbooked dust on a seat empty all of a step across 29 February" do
    leap = fork(parent_id: @q3, relation: "then", name: "To mid 2028", ends_on: "2028-06-30")
    call(UndatedSeat, plan_id: @plan_id, scenario_id: leap, role_id: @engineer.role_id, level_id: @e5.level_id, unit_id: @unit_id, fte: 1, basis: "new")
    time_to_hire(730)
    report = budget(scenario_id: leap)

    assert_equal [ {}, {}, {} ], %i[funded unfunded unbooked].map { natives(report[:total][it]) },
                 "the lag and the seat both count the step's 639 days out of 365"
    assert_equal [ 1, "1" ], report[:total][:unfunded].values_at(:positions, :fte)
  end

  context "in the budget" do
    setup do
      @line = ActsAsTenant.with_tenant(@tenant) do
        BudgetLine.create!(amount: 73_000, currency: "EUR", period: "year", starts_on: "2026-01-01", ends_on: "2026-12-31", origin: "new").id
      end
      2.times { open_position }
    end

    should "book each seat's lag on the seat, which draws only from the day it fills, leaving nothing negative" do
      report = budget

      assert_equal({ "EUR" => 12_400r }, natives(report[:total][:funded]), "each seat from 31 May to 30 June: 73,000 × 31 / 365")
      assert_equal [ {}, {}, {} ], [ natives(report[:total][:unfunded]), natives(report[:total][:unbooked]), natives(report[:forecast]) ]
      assert_equal "11800", report[:budget_lines].sole[:remaining][:amount]
      assert_equal [ 2, "2" ], report[:total][:funded].values_at(:positions, :fte), "head counts take the seats whatever their start"
    end

    should "take a line off over once the lag is booked on the seats it draws on" do
      line = budget[:budget_lines].sole

      assert_equal [ "24200", [] ], [ line[:approved][:amount], line[:over][:money] ], "the seats cost 48,400 before their lag"
    end

    should "book a lag on a seat priced at nothing as nothing" do
      ActsAsTenant.with_tenant(@tenant) do
        @e6 = create(:framework_level, role_id: @engineer.role_id, ordinal: 6)
        add_pay_band!(level: @e6, currency: "EUR", period: "year", minimum: 0, midpoint: 0, maximum: 0)
      end
      call(UndatedSeat, plan_id: @plan_id, scenario_id: @q2, role_id: @engineer.role_id, level_id: @e6.level_id, unit_id: @unit_id, fte: 1, basis: "new")
      report = budget

      assert_equal({ "EUR" => 12_400r }, natives(report[:total][:funded]), "the two priced seats, as before")
      assert_equal [ {}, {} ], [ natives(report[:total][:unfunded]), natives(report[:total][:unbooked]) ]
      assert_equal [ 3, "3" ], report[:total][:funded].values_at(:positions, :fte)
    end

    context "with an open seat whose on-cost is refused" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          @e6 = create(:framework_level, role_id: @engineer.role_id, ordinal: 6)
          add_pay_band!(level: @e6, currency: "USD", period: "year", minimum: 0, midpoint: 146_000, maximum: 200_000)
        end
        call(UndatedSeat, plan_id: @plan_id, scenario_id: @q2, role_id: @engineer.role_id, level_id: @e6.level_id, unit_id: @unit_id, fte: 1, basis: "new")
        laptop = { model: "itemised", params: { items: [ { name: "Laptop", amount: "2000", currency: "EUR" } ] } }
        call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id: @plan_id, rule: "on_cost", value: laptop)
      end

      should "book its lag on its base under base_only, so it costs only the days it is filled" do
        call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id: @plan_id, rule: "budget_basis", value: { basis: "base_only" })
        report = budget
        dollars = %i[funded unfunded].sum(0r) { natives(report[:total][it]).fetch("USD", 0r) }

        assert_equal 12_400r, dollars, "146,000 × 31 / 365, 31 May to 30 June, where it drew all 121 days' base before"
        assert_equal({ "EUR" => 12_400r }, natives(report[:total][:funded]).slice("EUR"), "the EUR seats, as before")
        assert_equal [ {}, false, [] ], [ natives(report[:total][:unbooked]), report[:forecast_on_cost], report[:unpriced] ]
      end

      should "price the lag's base, and leave the forecast's cost and run rate as they were" do
        time_to_hire(200)
        lag = ActsAsTenant.with_tenant(@tenant) do
          context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
          TeamPlanning::Cost.new(context:, plan: TeamPlanningPlan.find(@plan_id), scenario_id: @q2).call(at_end: false).forecast.rows.sole
        end

        assert_equal({ "EUR" => -75_000r * 2 * 121 / 365 }, lag.cost, "the EUR seats with their laptops, empty all 121 days; the refused seat has no cost")
        assert_equal({ "EUR" => -150_000r }, lag.run_rate)
        assert_equal({ "EUR" => -48_400r, "USD" => -48_400r }, lag.base, "146,000 × 121 / 365 for the refused seat")
      end

      should "give a member without see-pay every head count and no money" do
        call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id: @plan_id, rule: "budget_basis", value: { basis: "base_only" })
        viewer = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant)) }
        call(Operations::TeamPlanning::AddPlanMember, plan_id: @plan_id, person_id: viewer.person_id, role: "viewer")
        report = budget(as: viewer)

        assert_equal [ nil, nil, nil, nil ], [ report[:total][:funded][:native], report[:total][:unfunded][:native], report[:total][:unbooked][:native],
                                               report[:forecast_on_cost] ]
        assert_equal 3, report[:total][:funded][:positions] + report[:total][:unfunded][:positions]
      end
    end

    should "draw nothing for a seat still empty at the step's end" do
      time_to_hire(200)
      report = budget

      assert_equal [ {}, {}, {} ], %i[funded unfunded unbooked].map { natives(report[:total][it]) }
      assert_equal "24200", report[:budget_lines].sole[:remaining][:amount]
    end

    should "add up exactly on base pay under base_only, the lag's base share booked on the seat" do
      call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id: @plan_id, rule: "on_cost", value: { model: "flat", params: { percent: "10" } })
      inclusive = budget
      call(Operations::TeamPlanning::SetRule, plan_id: @plan_id, scenario_id: @plan_id, rule: "budget_basis", value: { basis: "base_only" })
      base_only = budget

      assert_equal({ "EUR" => 13_640r }, natives(inclusive[:total][:funded]), "6,200 and its 10% on-cost, twice")
      assert_equal({ "EUR" => 12_400r }, natives(base_only[:total][:funded]), "48,400 base pay less the lag's 36,000 base")
      assert_equal [ {}, false ], [ natives(base_only[:total][:unbooked]), base_only[:forecast_on_cost] ]
    end

    should "give a member without see-pay every head count and no money, the saving included" do
      viewer = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant)) }
      call(Operations::TeamPlanning::AddPlanMember, plan_id: @plan_id, person_id: viewer.person_id, role: "viewer")
      report = budget(as: viewer)

      assert_equal [ nil, nil, nil ], [ report[:total][:unbooked][:native], report[:units].sole[:unbooked][:native], report[:forecast_on_cost] ]
      assert_equal [ 2, "2" ], report[:total][:funded].values_at(:positions, :fte)
    end

    should "keep an archived plan's booking to the day it was archived, and a closed step's as the clock moves on" do
      archived = budget
      call(Operations::TeamPlanning::ArchivePlan, plan_id: @plan_id)
      travel_back
      travel_to Time.utc(2026, 8, 1, 9)

      assert_equal archived.except(:archived_on, :priced_on, :note), budget.except(:archived_on, :priced_on, :note)

      call(Operations::TeamPlanning::RestorePlan, plan_id: @plan_id)
      call(Operations::TeamPlanning::CloseStep, plan_id: @plan_id, scenario_id: @q2)
      closed = budget
      travel_to Time.utc(2026, 9, 1, 9)

      assert_empty natives(closed[:total][:funded]), "on 1 August both seats were still empty all Q2"
      assert_equal closed, budget
    end
  end
end
