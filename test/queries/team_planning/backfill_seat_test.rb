# frozen_string_literal: true

require "test_helper"

# What a backfill seat holds on each day of the second of two steps, with
# leavers gone in the first, leaving in the second with or without a date,
# people placed in it and placeholders hired into it, all built through the
# operations ([#476](https://github.com/espaliahq/espalia/issues/476)).
class TeamPlanning::BackfillSeatTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2025-12-01" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM
  BASE_ON = Date.new(2026, 1, 1)
  STEP = Date.new(2027, 1, 1)..Date.new(2027, 12, 31)
  OUT_OF_POST = %w[leaving not_started].freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @org = OrgGraph::CommandHandler.new(actor: SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    departments = SecureRandom.uuid_v7
    @engineering = SecureRandom.uuid_v7

    travel_to Time.utc(2025, 12, 15, 9)
    as_tenant do
      engineer = create(:framework_role, code: "E", name: "Software Engineer")
      @e5 = create(:framework_level, role_id: engineer.role_id, ordinal: 5, title: "Senior SWE")
      structure.define_taxonomy([ { level_id: departments, name: "Department" } ], effective_on: "2025-01-01")
      structure.create_unit(@engineering, "Engineering", level_id: departments, effective_on: "2025-01-01")
      add_pay_band!(level: @e5, location: nil, currency: "EUR", period: "year", minimum: 0, midpoint: 100_000, maximum: 200_000)
      ReferenceCurrency.create!(currency: "EUR")
      @planner = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @plan_id = SecureRandom.uuid_v7
      TeamPlanning::CommandHandler.new(actor: context_for(@planner)).create_plan(@plan_id, name: "Two years", base_on: BASE_ON)
    end
    @first = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, relation: "then", name: "2026", ends_on: "2026-12-31")[:scenario_id]
    @second = operation(Operations::TeamPlanning::ForkScenario, scenario_id: nil, parent_id: @first, relation: "then", name: "2027",
                                                                ends_on: "2027-12-31")[:scenario_id]
    operation(Operations::TeamPlanning::SetRule, scenario_id: @plan_id, rule: "time_to_hire", value: { days: "0" })
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def operation(operation, scenario_id: @second, **params)
    as_tenant { operation.call(context: context_for(@planner), params: { plan_id: @plan_id, scenario_id:, **params }.compact) }
  end

  def engineer(fte)
    as_tenant do
      person = create(:person, tenant: @tenant)
      @org.record_person(person.id, **ESPALIA, employment_status: "employed", title: "Software Engineer", level: "5", fte:)
      @org.set_membership(person.id, @engineering, **ESPALIA, allocation: 1.0)
      person.id
    end
  end

  # A seat and what fills and empties it. Each leaver is [fte, kind, date]:
  # kind :gone leaves in the first step, :leaving in the second, and a nil
  # date is no date. Each person is [fte, share], placed in the seat for
  # that share and in the unit for the rest. Each placeholder is its FTE.
  #
  # @return [Hash] the seat's id and the ids of everyone in it
  def build(seat_fte:, leavers: [], people: [], placeholders: [])
    seat = operation(Operations::TeamPlanning::SetPosition, scenario_id: @first, role_id: @e5.role_id, level_id: @e5.level_id,
                                                            unit_id: @engineering, fte: seat_fte, basis: "backfill")[:position_id]
    left = leavers.map do |fte, kind, leaves_on|
      engineer(fte).tap { operation(Operations::TeamPlanning::SetDeparture, scenario_id: kind == :gone ? @first : @second, person_id: it, position_id: seat, leaves_on:) }
    end
    placed = people.map do |fte, share|
      engineer(fte).tap do
        rest = ([ { unit_id: @engineering, allocation: 1 - share } ] if share < 1)
        operation(Operations::TeamPlanning::SetAssignment, person_id: it, placements: [ { position_id: seat, allocation: share }, *rest ])
      end
    end
    hires = placeholders.map do |fte|
      operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte:)[:placeholder_id].tap do
        operation(Operations::TeamPlanning::SetAssignment, person_id: it, placements: [ { position_id: seat, allocation: 1 } ])
      end
    end
    gone = left.zip(leavers).filter_map { |id, (_, kind, _)| id if kind == :gone }
    { seat:, fte: Rational(seat_fte.to_s), leavers: left, gone:, people: placed, placeholders: hires }
  end

  def figures
    plan = TeamPlanningPlan.find(@plan_id)
    as_tenant do
      { cost: TeamPlanning::Cost.new(context: context_for(@planner), plan:, scenario_id: @second).call.scenario,
        capacity: TeamPlanning::Capacity.split(context: context_for(@planner), plan:, scenario_id: @second).report }
    end
  end

  # The seat's own open lines, and the lines of everyone placed in it or
  # leaving it, in the seat's share only.
  def held_lines(cost, seat)
    ids = [ seat[:seat], *seat[:people], *seat[:placeholders] ]
    cost.lines.select { (ids.include?(it.seat_id) && it.position_id == seat[:seat]) || seat[:leavers].include?(it.seat_id) }
  end

  def counted(lines, day) = lines.select { it.held&.cover?(day) }.sum(0r) { it.fte * it.fraction }

  def counted_at_end(capacity, seat)
    capacity.seats.sum(0r) do |row|
      next 0r unless row.seat.id == seat[:seat] || seat.values_at(:people, :placeholders, :leavers).flatten.include?(row.seat.id)

      places = row.places.reject { OUT_OF_POST.include?(it.reason) }
      places = places.select { it.place.position_id == seat[:seat] } unless seat[:leavers].include?(row.seat.id)
      places.sum(0r) { row.seat.fte * it.place.allocation }
    end
  end

  def assert_holds_exactly(figures, seat, label)
    lines = held_lines(figures[:cost], seat)
    STEP.each { |day| assert_equal seat[:fte], counted(lines, day), "#{label} on #{day}" }
    assert_consistent(figures, seat, label)
  end

  def assert_consistent(figures, seat, label)
    lines = held_lines(figures[:cost], seat)
    assert(lines.none? { it.base.negative? || it.fte.negative? }, "#{label}: no negative line")
    (seat[:leavers] - seat[:gone] + seat[:placeholders]).each { |id| assert(lines.any? { it.seat_id == id }, "#{label}: a line for #{id}") }
    by_day = STEP.sum(0r) { |day| lines.select { it.held&.cover?(day) }.sum(0r) { it.yearly * it.fte * it.fraction / it.year_days } }
    assert_equal by_day, lines.sum(0r, &:base), "#{label}: the base is its lines' days"
    assert_equal counted(lines, STEP.end), counted_at_end(figures[:capacity], seat), "#{label}: capacity at the step's end"
  end

  should "hold a seat a leaver left in the first step, and another leaves in the second, exactly, with its placeholder after the second" do
    seat = build(seat_fte: 1, leavers: [ [ 0.5, :gone, "2026-06-30" ], [ 0.5, :leaving, "2027-06-30" ] ], placeholders: [ 0.5 ])
    result = figures

    assert_holds_exactly(result, seat, "earlier, dated and a placeholder")
    assert_equal [ Date.new(2027, 7, 1)..STEP.end ], result[:cost].lines.select { it.seat_id == seat[:placeholders].first }.map(&:held)
    assert_equal [ STEP ], result[:cost].lines.select { it.seat_id == seat[:seat] }.map(&:held), "the first leaver's share is open all step"
  end

  should "price every occupant of an over-placed seat for its own days, the first placeholder after the leaver and the second from the start" do
    seat = build(seat_fte: 1, leavers: [ [ 1, :leaving, "2027-06-30" ] ], placeholders: [ 1, 1 ])
    first, second = seat[:placeholders].sort
    result = figures
    held = ->(id) { result[:cost].lines.select { it.seat_id == id }.map(&:held) }

    assert_empty held.(seat[:seat]), "no open part is left, and none is negative"
    assert_equal [ Date.new(2027, 7, 1)..STEP.end ], held.(first), "the first placeholder takes the leaver's share"
    assert_equal [ STEP ], held.(second), "the second finds no part left, so holds the seat from its start"
    assert_equal [ STEP.begin..Date.new(2027, 6, 30) ], held.(seat[:leavers].first)
    lines = held_lines(result[:cost], seat)
    assert(lines.all? { it.base.positive? }, "everyone is priced")
    assert_equal [ 2r ], [ STEP.begin, Date.new(2027, 6, 30), Date.new(2027, 7, 1), STEP.end ].map { counted(lines, it) }.uniq,
                 "the seat holds the two FTE placed in it every day"
    assert_equal 2r, counted_at_end(result[:capacity], seat), "capacity counts both placeholders, and nothing open"
    assert_not(result[:capacity].seats.any? { it.seat.id == seat[:seat] }, "capacity has no open part for the seat")
  end

  def timeline = operation(Operations::TeamPlanning::Timeline, scenario_id: @second)

  should "price and count nothing for a bridge that ends before the step, and hire the placeholder in the step it starts" do
    seat = build(seat_fte: 1, leavers: [ [ 0.5, :gone, "2026-03-31" ] ])
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, scenario_id: @first, label: "Engineer", fte: 1)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, scenario_id: @first, person_id: hire, placements: [ { position_id: seat[:seat], allocation: 1 } ])
    seat[:placeholders] << hire
    result = figures

    assert_holds_exactly(result, seat, "a bridge before the step")
    assert_equal [ STEP ], result[:cost].lines.select { it.seat_id == hire }.map(&:held)
    assert_equal [ [ nil, 0r ] ], result[:cost].lines.select { it.seat_id == seat[:seat] }.map { [ it.held, it.base ] },
                 "the bridge to 31 Mar 2026 holds no day of the step"
    assert_not(result[:capacity].seats.any? { it.seat.id == seat[:seat] }, "capacity has no open part for the seat")
    assert_equal [ 1, 0 ], timeline[:walk].drop(1).pluck(:hires), "the placeholder is hired in the first step"
  end

  should "price and count nothing for a bridge that opens after the step, and leave its placeholder unhired" do
    later = operation(Operations::TeamPlanning::SetPosition, scenario_id: @first, role_id: @e5.role_id, level_id: @e5.level_id,
                                                             unit_id: @engineering, fte: 0.5, basis: "new", target_start: "2028-03-01")[:position_id]
    seat = build(seat_fte: 0.5, leavers: [ [ 0.5, :leaving, "2027-12-31" ] ])
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: later, allocation: 0.5 }, { position_id: seat[:seat], allocation: 0.5 } ])
    seat[:placeholders] << hire
    result = figures

    assert_holds_exactly(result, seat, "a bridge after the step")
    assert_equal [ nil, nil ], result[:cost].lines.select { it.seat_id == hire }.map(&:held), "the placeholder starts once its later seat does, in 2028"
    bridge = result[:cost].lines.select { it.seat_id == seat[:seat] }
    assert_equal [ [ nil, 0r ] ], bridge.map { [ it.held, it.base ] }, "the bridge from 1 Jan 2028 holds no day of the step"
    assert_empty result[:cost].lines.select { it.seat_id == later }, "the placeholder takes all of its first seat"
    places = result[:capacity].seats.select { it.seat.id == seat[:seat] }.flat_map(&:places)
    assert_equal [ "not_started" ], places.map(&:reason).uniq, "the bridge reads not started at the step's end"
    assert_equal [ 0, 0 ], timeline[:walk].drop(1).pluck(:hires), "the placeholder is hired in neither step"
  end

  should "list a seat open only through a bridge in id order among the open seats" do
    later = operation(Operations::TeamPlanning::SetPosition, scenario_id: @first, role_id: @e5.role_id, level_id: @e5.level_id,
                                                             unit_id: @engineering, fte: 0.5, basis: "new", target_start: "2028-03-01")[:position_id]
    seat = build(seat_fte: 0.5, leavers: [ [ 0.5, :leaving, "2027-06-30" ] ])
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
    operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: [ { position_id: later, allocation: 0.5 }, { position_id: seat[:seat], allocation: 0.5 } ])
    # Undated, as seats were before the start-date rule ([#475](https://github.com/espaliahq/espalia/issues/475)): this test reads an undated seat's opening.
    open = operation(UndatedSeat, scenario_id: @first, role_id: @e5.role_id, level_id: @e5.level_id,
                     unit_id: @engineering, fte: 0.5, basis: "new")[:position_id]
    assert_operator seat[:seat], :<, open, "the bridged seat's id sorts first"

    positions = figures[:capacity].seats.select { it.seat.kind == "position" }.map { it.seat.id }

    assert_equal [ seat[:seat], open ], positions, "open seats run by position id, the bridge's among them"
  end

  def open_seat(fte, hiring_status: nil)
    # Undated, as seats were before the start-date rule ([#475](https://github.com/espaliahq/espalia/issues/475)): these tests read an undated seat's opening.
    operation(UndatedSeat, scenario_id: @first, role_id: @e5.role_id, level_id: @e5.level_id,
              unit_id: @engineering, fte:, basis: "new", hiring_status:)[:position_id]
  end

  def seat_of(id, fte) = { seat: id, fte: Rational(fte.to_s), leavers: [], gone: [], people: [], placeholders: [] }

  def place(hire, shares) = operation(Operations::TeamPlanning::SetAssignment, person_id: hire, placements: shares.map { |seat, allocation| { position_id: seat, allocation: } })

  def snapshot
    result = figures
    { lines: result[:cost].lines.map { [ it.seat_id, it.position_id, it.fte, it.fraction, it.held, it.base ] }.sort_by(&:to_s),
      capacity: result[:capacity].seats.map { |row| [ row.seat.id, row.seat.fte, row.places.map { [ it.place.position_id, it.place.allocation, it.reason ] }.sort_by(&:to_s) ] }.sort_by(&:to_s),
      walk: timeline[:walk] }
  end

  should "give the same figures for a placeholder in two seats whichever it is placed in first, starting once both have opened" do
    open = seat_of(open_seat(0.5), 0.5)
    backfill = build(seat_fte: 0.5, leavers: [ [ 0.5, :leaving, "2027-06-30" ] ])
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
    [ open, backfill ].each { it[:placeholders] << hire }

    place(hire, [ [ open[:seat], 0.5 ], [ backfill[:seat], 0.5 ] ])
    open_first = snapshot
    result = figures
    place(hire, [ [ backfill[:seat], 0.5 ], [ open[:seat], 0.5 ] ])

    assert_equal open_first, snapshot, "the order of its placements changes nothing"
    [ open, backfill ].each { assert_holds_exactly(result, it, "seat #{it[:seat]}") }
    assert_equal [ Date.new(2027, 7, 1)..STEP.end ] * 2, result[:cost].lines.select { it.seat_id == hire }.map(&:held),
                 "the hire starts the day after the leaver goes, in both seats"
    assert_equal [ STEP.begin..Date.new(2027, 6, 30) ], result[:cost].lines.select { it.seat_id == open[:seat] }.map(&:held),
                 "the open seat's share is open until the hire arrives"
  end

  should "start a placeholder by every seat it is placed in, even one that has no part left for it" do
    full = build(seat_fte: 1, people: [ [ 1, 1 ] ])
    later = seat_of(operation(Operations::TeamPlanning::SetPosition, scenario_id: @first, role_id: @e5.role_id, level_id: @e5.level_id,
                                                                     unit_id: @engineering, fte: 0.5, basis: "new", target_start: "2027-07-01")[:position_id], 0.5)
    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
    place(hire, [ [ full[:seat], 0.5 ], [ later[:seat], 0.5 ] ])
    result = figures

    assert_equal [ Date.new(2027, 7, 1)..STEP.end ] * 2, result[:cost].lines.select { it.seat_id == hire }.map(&:held),
                 "the full seat gives no part, and the hire starts with the later seat in both"
    assert_empty result[:cost].lines.select { it.seat_id == full[:seat] }, "the full seat has nothing open"
    assert_consistent(result, later, "the later seat")
    assert_equal [ 0, 1 ], timeline[:walk].drop(1).pluck(:hires), "hired in the step the later seat starts"
  end

  [ [ :held, :recruiting ], [ :recruiting, :held ] ].each do |order|
    should "leave a placeholder half in a seat on hold unstarted, and its share of the other seat open all step, placed #{order.join(' then ')}" do
      seats = { held: seat_of(open_seat(0.5, hiring_status: "on_hold"), 0.5), recruiting: seat_of(open_seat(0.5, hiring_status: "recruiting"), 0.5) }
      hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: 1)[:placeholder_id]
      place(hire, order.map { [ seats[it][:seat], 0.5 ] })
      result = figures
      held = ->(id) { result[:cost].lines.select { it.seat_id == id }.sum(0r, &:base) }

      assert_equal 0r, held.(hire), "the hire is never priced"
      assert_equal 0r, held.(seats[:held][:seat]), "the held seat counts nothing"
      assert_equal [ STEP ], result[:cost].lines.select { it.seat_id == seats[:recruiting][:seat] }.map(&:held), "the recruiting seat's share is open all step"
      assert_holds_exactly(result, seats[:recruiting], "the recruiting seat")
      assert_equal [ 0, 0 ], timeline[:walk].drop(1).pluck(:hires), "the placeholder is hired in neither step"
    end
  end

  # Seats drawn at random whose occupants fit: their leavers and people
  # beside each other, their people and placeholders once the leavers have
  # gone. Each holds exactly its FTE on every day.
  SEATS = 120
  FTES = [ 1r, 4/5r, 1/2r, 1/5r ].freeze
  DATES = %w[2027-01-31 2027-03-31 2027-06-30 2027-09-30 2027-12-30 2027-12-31].freeze
  KINDS = [ [ :leaving, :dated ], [ :leaving, nil ], [ :gone, :dated ], [ :gone, nil ] ].freeze

  def self.draw(random, seat_fte)
    room = seat_fte
    leavers = Array.new(random.rand(0..3)).filter_map do
      fte = FTES.select { it <= room }.sample(random:) or next
      room -= fte
      kind, dated = KINDS.sample(random:)
      [ fte.to_f, kind, (dated && (kind == :gone ? DATES.sample(random:).sub("2027", "2026") : DATES.sample(random:))) ]
    end
    people = Array.new(random.rand(0..2)).filter_map do
      fte, share = FTES.sample(random:), [ 1r, 1/2r ].sample(random:)
      next if fte * share > room

      room -= fte * share
      [ fte.to_f, share.to_f ]
    end
    open = seat_fte - people.sum { Rational(it[0].to_s) * Rational(it[1].to_s) }
    placeholders = Array.new(random.rand(0..2)).filter_map do
      fte = FTES.select { it <= open }.sample(random:) or next
      open -= fte
      fte.to_f
    end
    { seat_fte: seat_fte.to_f, leavers:, people:, placeholders: }
  end

  should "hold exactly its FTE on every day, in #{SEATS} seats drawn at random whose occupants fit" do
    random = Random.new(476)
    specs = Array.new(SEATS) { self.class.draw(random, [ 1r, 4/5r, 1/2r ].sample(random:)) }
    seats = specs.map { build(**it) }
    pairs = seats.zip(specs).each_slice(2).filter_map { |pair| two_seat_hire(random, pair, fit: true) }
    result = figures

    seats.zip(specs).each { |seat, spec| assert_holds_exactly(result, seat, spec.inspect) }
    assert_operator pairs.size, :>=, SEATS / 12, "enough seats share a placeholder"
  end

  should "price every occupant once and match capacity, in #{SEATS / 2} seats drawn at random with placeholders beyond their FTE" do
    random = Random.new(654)
    specs = Array.new(SEATS / 2) do
      spec = self.class.draw(random, [ 1r, 4/5r, 1/2r ].sample(random:))
      spec.merge(placeholders: spec[:placeholders] + Array.new(random.rand(1..2)) { FTES.sample(random:).to_f })
    end
    seats = specs.map { build(**it) }
    seats.zip(specs).each_slice(2).each { two_seat_hire(random, it, fit: false) }
    result = figures

    seats.zip(specs).each { |seat, spec| assert_consistent(result, seat, spec.inspect) }
  end

  should "hold exactly its FTE on every day, in #{SEATS / 4} seats drawn at random sharing a placeholder with a seat on hold" do
    random = Random.new(4760)
    specs = Array.new(SEATS / 4) { self.class.draw(random, [ 1r, 4/5r, 1/2r ].sample(random:)) }
    seats = specs.map { build(**it) }
    held = seats.map { seat_of(open_seat(1, hiring_status: "on_hold"), 1) }
    hires = seats.zip(specs, held).map { |seat, spec, on_hold| two_seat_hire(random, [ [ seat, spec ], [ on_hold, { seat_fte: 1, people: [], placeholders: [] } ] ], fit: true) }
    result = figures

    seats.zip(specs).each { |seat, spec| assert_holds_exactly(result, seat, spec.inspect) }
    assert(held.none? { |seat| result[:cost].lines.any? { it.position_id == seat[:seat] && it.base.positive? } }, "no seat on hold is priced")
    assert_operator hires.compact.size, :>=, SEATS / 16, "enough seats share a placeholder with a seat on hold"
  end

  # One placeholder in both seats of a pair, for a share of its FTE in each,
  # listed in either order. Fitting, it takes no more than each seat has open.
  def two_seat_hire(random, pair, fit:)
    fte, share = FTES.sample(random:), [ 1/2r, 4/5r ].sample(random:)
    shares = pair.map(&:first).zip([ share, 1 - share ])
    return if fit && pair.zip(shares).any? { |(_, spec), (_, part)| fte * part > room(spec) }

    hire = operation(Operations::TeamPlanning::SetPlaceholderHire, label: "Engineer", fte: fte.to_f)[:placeholder_id]
    place(hire, shares.map { |seat, part| [ seat[:seat], part.to_f ] }.shuffle(random:))
    pair.each do |seat, spec|
      seat[:placeholders] << hire
      spec[:placeholders] += [ "#{fte} for #{shares.to_h[seat]}" ]
    end
  end

  def room(spec)
    Rational(spec[:seat_fte].to_s) - spec[:people].sum(0r) { |fte, share| Rational(fte.to_s) * Rational(share.to_s) } - spec[:placeholders].sum(0r) { Rational(it.to_s) }
  end
end
