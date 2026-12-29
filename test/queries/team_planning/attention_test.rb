# frozen_string_literal: true

require "test_helper"

class TeamPlanning::AttentionTest < ActiveSupport::TestCase
  B = TeamPlanning::Baseline
  LEVEL, ROOT, LIVE, RETIRED, GONE, PERSON = Array.new(6) { SecureRandom.uuid_v7 }

  setup { ActsAsTenant.current_tenant = create(:tenant) }
  teardown { ActsAsTenant.current_tenant = nil }

  def map(**overrides)
    B::Map.new(base_on: Date.new(2027, 1, 1), known_on: Date.new(2027, 1, 1), units: [ unit(ROOT, nil), unit(LIVE, ROOT) ],
               retired_units: [ unit(RETIRED, ROOT) ], people: [], unassigned_ids: [], positions: [], names: {},
               rules: B::Rules.new(plan_id: ROOT, defaults: {}, by_subject: {}),
               **overrides)
  end

  # PERSON heads the tree, so a test on another check isn't also told they have no manager.
  def unit(id, parent_id) = B::Unit.new(id:, name: "Unit", parent_id:, level_id: LEVEL, owner_ids: parent_id ? [] : [ PERSON ])

  def change(kind, subject_id, **end_state) = kind.new(data: { plan_id: ROOT, scenario_id: ROOT, subject_id:, set_by_id: PERSON, **end_state })

  def member(id = PERSON, places: [ [ LIVE, 1 ] ], **line)
    B::Member.new(id:, title: nil, level: nil, manager_id: nil, cost_centre: nil, site: nil, country: nil, fte: 1,
                  employment_type: nil, memberships: places.map { |unit_id, allocation| B::Membership.new(unit_id:, allocation:, role: nil) },
                  **line)
  end

  def reasons(map, changes = {}) = TeamPlanning::Attention.new(map, changes).call.map(&:reason)

  should "count a target start as passed from the tenant's midnight, ahead of UTC and behind it" do
    seat = B::Position.new(id: "late", role_id: nil, level_id: nil, unit_id: LIVE, fte: 1, basis: "new", role_name: "Engineer", level_name: nil,
                           target_start: Date.new(2026, 4, 30))
    late = ->(zone, at) do
      ActsAsTenant.with_tenant(create(:tenant, time_zone: zone)) do
        travel_to(at) { TeamPlanning::Attention.new(map(positions: [ seat ]), {}).call.select { it.check == :late_hires }.map(&:subject_id) }
      end
    end

    assert_equal %w[late], late.("Asia/Tokyo", Time.utc(2026, 4, 30, 15, 30)), "already 1 May in Tokyo"
    assert_empty late.("America/Los_Angeles", Time.utc(2026, 5, 1, 3)), "still 30 Apr in Los Angeles"
  end

  should "mark an open seat whose target start has passed, by the FTE still open, and nothing dated ahead, on hold, undated or full" do
    seat = ->(id, fte: 1, **hiring) { B::Position.new(id:, role_id: nil, level_id: nil, unit_id: LIVE, fte:, basis: "new", role_name: "Engineer", level_name: nil, **hiring) }
    positions = [ seat.("late", fte: 2, target_start: Date.new(2026, 4, 1)), seat.("ahead", target_start: Date.new(2026, 6, 1)),
                  seat.("held", hiring_status: "on_hold", target_start: Date.new(2026, 4, 1)), seat.("undated"),
                  seat.("full", target_start: Date.new(2026, 4, 1)) ]
    placed = member(places: []).with(memberships: %w[late full].map { B::Membership.new(unit_id: LIVE, position_id: it, allocation: 0.5, role: nil) })
    items = TeamPlanning::Attention.new(map(positions:, people: [ placed.with(fte: 2) ]), {}, today: Date.new(2026, 5, 1)).call

    assert_equal [ [ "late", "position", "Its target start, 1 Apr 2026, has passed with 1 FTE still open" ] ],
                 items.select { it.check == :late_hires }.map { [ it.subject_id, it.facet, it.reason ] }
    assert_empty TeamPlanning::Attention.new(map(positions:, people: [ placed.with(fte: 2) ]), {}, today: Date.new(2026, 4, 1)).call
                                        .select { it.check == :late_hires }, "a start today has not passed"
  end

  should "flag an open seat with no target start, a backfill nobody is linked to included, but not a dated or full one" do
    seat = ->(id, basis: "new", **hiring) { B::Position.new(id:, role_id: nil, level_id: nil, unit_id: LIVE, fte: 1, basis:, role_name: "Engineer", level_name: nil, **hiring) }
    positions = [ seat.("undated"), seat.("backfill", basis: "backfill"), seat.("dated", target_start: Date.new(2027, 4, 1)),
                  seat.("held", hiring_status: "on_hold"), seat.("full") ]
    placed = member.with(memberships: [ B::Membership.new(unit_id: LIVE, position_id: "full", allocation: 1, role: nil) ])
    items = TeamPlanning::Attention.new(map(positions:, people: [ placed ]), {}).call.select { it.check == :undated_seats }

    assert_equal [ [ "backfill", "position", "No target start" ], [ "held", "position", "No target start" ],
                   [ "undated", "position", "No target start" ] ],
                 items.map { [ it.subject_id, it.facet, it.reason ] }.sort
  end

  should "name a seat a leaver with no leaving date is linked to as waiting for one, and not flag one whose leaver is dated" do
    seat = ->(id) { B::Position.new(id:, role_id: nil, level_id: nil, unit_id: LIVE, fte: 1, basis: "new", role_name: "Engineer", level_name: nil) }
    leaver = ->(id, position_id, **leaves_on) { member(id).with(departure: { leaves_in_id: ROOT, position_id:, **leaves_on }) }
    people = [ leaver.(SecureRandom.uuid_v7, "waiting"), leaver.(SecureRandom.uuid_v7, "dated", leaves_on: "2027-02-28") ]
    items = TeamPlanning::Attention.new(map(positions: [ seat.("waiting"), seat.("dated") ], people:), {}).call.select { it.check == :undated_seats }

    assert_equal [ [ "waiting", "position", "Waiting for a leaving date" ] ], items.map { [ it.subject_id, it.facet, it.reason ] }
  end

  should "flag a mixed seat part by part: the leaver's part waits, and the rest has no target start" do
    seat = B::Position.new(id: "mixed", role_id: nil, level_id: nil, unit_id: LIVE, fte: 1.5, basis: "new", role_name: "Engineer", level_name: nil)
    leaver = member(SecureRandom.uuid_v7).with(departure: { leaves_in_id: ROOT, position_id: "mixed" })
    items = TeamPlanning::Attention.new(map(positions: [ seat ], people: [ leaver ]), {}).call.select { it.check == :undated_seats }

    assert_equal [ [ "mixed", "No target start" ], [ "mixed", "Waiting for a leaving date" ] ], items.map { [ it.subject_id, it.reason ] }.sort
  end

  should "mark a place that counts for no capacity, but not a leaver's, a forgotten override's or a closed position's" do
    position = SecureRandom.uuid_v7
    unclassified = { "no_model" => nil, "leaving" => nil, "override_unknown" => nil, "closed_position" => position }.map do |reason, position_id|
      place = TeamPlanning::CapacityModel::Place.new(unit_id: LIVE, allocation: 1r, allocation_known: true, role_id: nil, level_id: nil, position_id:)
      seat = TeamPlanning::CapacityModel::Seat.new(id: PERSON, kind: "person", fte: 1r, fte_known: true, places: [ place ])
      [ TeamPlanning::Capacity::Seat.new(seat:, places: []),
        TeamPlanning::Capacity::Place.new(place:, model: nil, chosen_for: nil, figure: nil, reason:) ]
    end

    items = TeamPlanning::Attention.new(map, {}, unclassified:).call
    assert_equal [ [ PERSON, "capacity:#{LIVE}", "Counts for no capacity: no capacity model is chosen for the role or its family" ] ],
                 items.map { [ it.subject_id, it.facet, it.reason ] }
  end

  should "name a place in no unit as unassigned, so every capacity facet has a place" do
    place = TeamPlanning::CapacityModel::Place.new(unit_id: nil, allocation: 1r, allocation_known: true, role_id: nil, level_id: nil, position_id: nil)
    seat = TeamPlanning::CapacityModel::Seat.new(id: PERSON, kind: "person", fte: 1r, fte_known: true, places: [ place ])
    unclassified = [ [ TeamPlanning::Capacity::Seat.new(seat:, places: []),
                       TeamPlanning::Capacity::Place.new(place:, model: nil, chosen_for: nil, figure: nil, reason: "no_model") ] ]

    assert_equal [ "capacity:unassigned" ], TeamPlanning::Attention.new(map, {}, unclassified:).call.map(&:facet)
  end

  should "name each subject the way the map does, leaving out what it no longer holds" do
    named = map(units: [ unit(ROOT, nil), B::Unit.new(id: LIVE, name: "Payments", parent_id: ROOT, level_id: LEVEL, owner_ids: []) ],
                retired_units: [ B::Unit.new(id: RETIRED, name: "Risk", parent_id: ROOT, level_id: LEVEL, owner_ids: []) ],
                positions: [ B::Position.new(id: "p1", role_id: nil, level_id: nil, unit_id: LIVE, fte: 1, basis: "backfill", role_name: "Engineer", level_name: nil) ],
                successions: [ B::Succession.new(id: "s1", predecessor_ids: [ RETIRED, GONE ], successor_ids: [ LIVE ]) ],
                names: { PERSON => "Ada Quill" })
    forgotten = SecureRandom.uuid_v7
    forgotten_seat = SecureRandom.uuid_v7
    items = [ [ PERSON, "assignment" ], [ forgotten, "reporting_line" ], [ RETIRED, "unit" ], [ GONE, "unit" ], [ "p1", "position" ],
              [ "p2", "position" ], [ "s1", "succession" ], [ "p1", "capacity:#{LIVE}" ],
              [ forgotten_seat, "capacity:unassigned" ] ]
            .map { |subject_id, facet| TeamPlanning::Attention::Item.new(subject_id:, facet:, reason: "", change: nil) }

    assert_equal({ PERSON => "Ada Quill", forgotten => Person::FORMER_MEMBER, RETIRED => "Risk", "p1" => "Backfill: Engineer",
                   "s1" => "Risk, A removed unit → Payments", forgotten_seat => Person::FORMER_MEMBER }, TeamPlanning::Attention.names_of(named, items))
  end

  should "number positions alike in one unit the way the map does, for a funding item too" do
    alike = %w[p1 p2].map { B::Position.new(id: it, role_id: nil, level_id: nil, unit_id: LIVE, fte: 1, basis: "backfill", role_name: "Engineer", level_name: nil) }
    elsewhere = B::Position.new(id: "p3", role_id: nil, level_id: nil, unit_id: ROOT, fte: 1, basis: "backfill", role_name: "Engineer", level_name: nil)
    named = map(positions: alike + [ elsewhere ])
    items = [ [ "p1", "position" ], [ "p2", "capacity:#{LIVE}" ], [ "p3", "funding" ] ]
            .map { |subject_id, facet| TeamPlanning::Attention::Item.new(subject_id:, facet:, reason: "", change: nil) }

    assert_equal({ "p1" => "Backfill: Engineer (1)", "p2" => "Backfill: Engineer (2)", "p3" => "Backfill: Engineer" },
                 TeamPlanning::Attention.names_of(named, items))
  end

  should "name the check that found each item" do
    place = TeamPlanning::CapacityModel::Place.new(unit_id: nil, allocation: 1r, allocation_known: true, role_id: nil, level_id: nil, position_id: nil)
    seat = TeamPlanning::CapacityModel::Seat.new(id: PERSON, kind: "person", fte: 1r, fte_known: true, places: [ place ])
    unclassified = [ [ TeamPlanning::Capacity::Seat.new(seat:, places: []),
                       TeamPlanning::Capacity::Place.new(place:, model: nil, chosen_for: nil, figure: nil, reason: "no_model") ] ]

    assert_equal %i[leavers unclassified],
                 TeamPlanning::Attention.new(map(people: [ member ]), {}, left_ids: [ PERSON ], unclassified:).call.map(&:check)
  end

  should "credit the level change that left a place with no level, when it lands after the placement" do
    place = TeamPlanning::CapacityModel::Place.new(unit_id: LIVE, allocation: 1r, allocation_known: true, role_id: nil, level_id: nil, position_id: nil)
    seat = TeamPlanning::CapacityModel::Seat.new(id: PERSON, kind: "person", fte: 1r, fte_known: true, places: [ place ])
    unclassified = [ [ TeamPlanning::Capacity::Seat.new(seat:, places: []),
                       TeamPlanning::Capacity::Place.new(place:, model: nil, chosen_for: nil, figure: nil, reason: "no_level") ] ]
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    levelled = change(TeamPlanning::Events::LevelSet, PERSON)
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, [ PERSON, TeamPlanning::Attention::LEVEL ] => levelled }

    assert_same levelled, TeamPlanning::Attention.new(map, changes, unclassified:).call.sole.change
  end

  should "credit the position's later change for an occupant it left uncovered" do
    position_id = SecureRandom.uuid_v7
    place = TeamPlanning::CapacityModel::Place.new(unit_id: LIVE, allocation: 1r, allocation_known: true, role_id: nil, level_id: nil, position_id:)
    seat = TeamPlanning::CapacityModel::Seat.new(id: PERSON, kind: "person", fte: 1r, fte_known: true, places: [ place ])
    unclassified = [ [ TeamPlanning::Capacity::Seat.new(seat:, places: []),
                       TeamPlanning::Capacity::Place.new(place:, model: nil, chosen_for: nil, figure: nil, reason: "no_model") ] ]
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    recast = change(TeamPlanning::Events::PositionSet, position_id)
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, [ position_id, TeamPlanning::Attention::POSITION ] => recast }

    assert_same recast, TeamPlanning::Attention.new(map, changes, unclassified:).call.sole.change
  end

  def uncovered(reason, position_id: nil, unit_id: LIVE)
    place = TeamPlanning::CapacityModel::Place.new(unit_id:, allocation: 1r, allocation_known: true, role_id: nil, level_id: nil, position_id:)
    seat = TeamPlanning::CapacityModel::Seat.new(id: PERSON, kind: "person", fte: 1r, fte_known: true, places: [ place ])
    [ [ TeamPlanning::Capacity::Seat.new(seat:, places: []), TeamPlanning::Capacity::Place.new(place:, model: nil, chosen_for: nil, figure: nil, reason:) ] ]
  end

  should "credit a later capacity rule, at the place's unit or above it, for a place it left with no model" do
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    plan_wide = change(TeamPlanning::Events::RuleSet, ROOT, rule: "capacity_model", value: {})
    elsewhere = change(TeamPlanning::Events::RuleSet, RETIRED, rule: "capacity_model", value: {})
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, plan_wide.key => plan_wide, elsewhere.key => elsewhere }

    assert_same plan_wide, TeamPlanning::Attention.new(map, changes, unclassified: uncovered("no_model")).call.sole.change
    assert_same placed, TeamPlanning::Attention.new(map, changes, unclassified: uncovered("no_title")).call.sole.change
  end

  should "credit the capacity rule that decided a place has no model, or the wrong one, though the placement landed later" do
    plan_wide = change(TeamPlanning::Events::RuleSet, ROOT, rule: "capacity_model", value: {})
    at_unit = change(TeamPlanning::Events::RuleSet, LIVE, rule: "capacity_model", value: { "roles" => {} })
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    rules = B::Rules.new(plan_id: ROOT, defaults: {}, by_subject: { ROOT => { "capacity_model" => {} }, LIVE => { "capacity_model" => {} } })
    changes = { plan_wide.key => plan_wide, at_unit.key => at_unit, [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed }

    %w[no_model unknown_model].each do |reason|
      item = TeamPlanning::Attention.new(map(rules:), changes, unclassified: uncovered(reason)).call.sole
      assert_same at_unit, item.change
      assert_equal [ LIVE ], item.unit_ids
    end
    assert_same plan_wide, TeamPlanning::Attention.new(map(rules: rules.with(by_subject: { ROOT => { "capacity_model" => {} } })),
                                                       changes.except(at_unit.key), unclassified: uncovered("no_model")).call.sole.change
  end

  should "credit the nearest capacity rule, though the plan-wide one landed after it" do
    at_unit = change(TeamPlanning::Events::RuleSet, LIVE, rule: "capacity_model", value: { "roles" => {} })
    plan_wide = change(TeamPlanning::Events::RuleSet, ROOT, rule: "capacity_model", value: {})
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    rules = B::Rules.new(plan_id: ROOT, defaults: {}, by_subject: { ROOT => { "capacity_model" => {} }, LIVE => { "capacity_model" => {} } })
    changes = { at_unit.key => at_unit, plan_wide.key => plan_wide, [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed }

    %w[no_model unknown_model].each do |reason|
      assert_same at_unit, TeamPlanning::Attention.new(map(rules:), changes, unclassified: uncovered(reason)).call.sole.change
    end
  end

  REPORT, OTHER_REPORT = Array.new(2) { SecureRandom.uuid_v7 }

  def priced_seat(kind: "person", id: PERSON, units: [ LIVE ], overloaded: true, overridden: false, position_id: nil)
    working = [ TeamPlanning::CapacityModel::Step.new(label: "Base at L3", amount: 1r, op: "+"),
                *[ REPORT, OTHER_REPORT ].map { TeamPlanning::CapacityModel::Step.new(label: "Report, direct", amount: -0.65r, op: "+", subject_id: it) } ]
    calculated = TeamPlanning::CapacityModel::Figure.new(amount: 0r, working:, overloaded:, excess: overloaded ? 0.3r : 0r)
    places = units.map do |unit_id|
      place = TeamPlanning::CapacityModel::Place.new(unit_id:, allocation: 1r, allocation_known: true, role_id: nil, level_id: nil, position_id:)
      figure = overridden ? TeamPlanning::CapacityModel::Figure.new(amount: 2r, working: []) : calculated
      TeamPlanning::Capacity::Place.new(place:, model: "units", chosen_for: "family", figure:, reason: nil,
                                        calculated: (calculated if overridden), overridden:)
    end
    seat = TeamPlanning::CapacityModel::Seat.new(id:, kind:, fte: 1r, fte_known: true, places: places.map(&:place))
    TeamPlanning::Capacity::Seat.new(seat:, places:)
  end

  def overloads(priced, changes: {}, map: self.map) = TeamPlanning::Attention.new(map, changes, priced:).call

  should "mark a manager whose reports cost more than the seat delivers, once however many places they hold" do
    items = overloads([ priced_seat(units: [ LIVE, ROOT ]), priced_seat(id: REPORT, overloaded: false) ])

    assert_equal [ [ PERSON, "capacity", "Managing 2 reports costs 0.3 more than the seat delivers", [ LIVE, ROOT ] ] ],
                 items.map { [ it.subject_id, it.facet, it.reason, it.unit_ids ] }
  end

  should "mark an open manager position that prices as overloaded, as a filled seat is, so leaving it empty never hides the load" do
    position_id = SecureRandom.uuid_v7

    assert_equal [ [ position_id, "Managing 2 reports costs 0.3 more than the seat delivers" ] ],
                 overloads([ priced_seat(kind: "position", id: position_id) ]).map { [ it.subject_id, it.reason ] }
  end

  should "still mark an overloaded manager whose figure is overridden, as the reports still cost what they cost" do
    assert_equal [ "Managing 2 reports costs 0.3 more than the seat delivers; its figure is overridden" ],
                 overloads([ priced_seat(overridden: true) ]).map(&:reason)
  end

  should "credit the report's later line, or the capacity rule, over the manager's own placement" do
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    line = change(TeamPlanning::Events::ReportingLineSet, OTHER_REPORT)
    rule = change(TeamPlanning::Events::RuleSet, ROOT, rule: "capacity_model", value: {})
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, [ OTHER_REPORT, TeamPlanning::Attention::LINE ] => line }

    ruled = map(rules: B::Rules.new(plan_id: ROOT, defaults: {}, by_subject: { ROOT => { "capacity_model" => {} } }))

    assert_same line, overloads([ priced_seat ], changes:, map: ruled).sole.change
    assert_same rule, overloads([ priced_seat ], changes: changes.merge(rule.key => rule), map: ruled).sole.change
    assert_same placed, overloads([ priced_seat ], changes: changes.except([ OTHER_REPORT, TeamPlanning::Attention::LINE ])).sole.change
  end

  should "credit only the capacity rule that chose the seat's model, not a later one further up" do
    at_unit = change(TeamPlanning::Events::RuleSet, LIVE, rule: "capacity_model", value: {})
    plan_wide = change(TeamPlanning::Events::RuleSet, ROOT, rule: "capacity_model", value: {})
    rules = B::Rules.new(plan_id: ROOT, defaults: {}, by_subject: { ROOT => { "capacity_model" => {} }, LIVE => { "capacity_model" => {} } })

    assert_same at_unit, overloads([ priced_seat ], changes: { at_unit.key => at_unit, plan_wide.key => plan_wide }, map: map(rules:)).sole.change
  end

  should "credit a later edit to the position the manager fills" do
    position_id = SecureRandom.uuid_v7
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    edited = change(TeamPlanning::Events::PositionSet, position_id)
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, [ position_id, TeamPlanning::Attention::POSITION ] => edited }

    assert_same edited, overloads([ priced_seat(position_id:) ], changes:).sole.change
  end

  should "credit an open seat's own change when the report is a position" do
    position_id = SecureRandom.uuid_v7
    position = B::Position.new(id: position_id, unit_id: LIVE, role_id: nil, level_id: nil, fte: 1, basis: "new", role_name: nil, level_name: nil,
                               target_start: Date.new(2027, 1, 1))
    moved = change(TeamPlanning::Events::PositionSet, position_id)
    seat = priced_seat
    working = seat.places.first.figure.working.map { it.subject_id == REPORT ? it.with(subject_id: position_id) : it }
    seat = seat.with(places: seat.places.map { it.with(figure: it.figure.with(working:)) })

    assert_same moved, overloads([ seat ], changes: { [ position_id, TeamPlanning::Attention::POSITION ] => moved }, map: map(positions: [ position ])).sole.change
  end

  should "credit a report's later level, its placement, or the position that gives the report its level when they have none of their own, as a junior report costs more" do
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    line = change(TeamPlanning::Events::ReportingLineSet, REPORT)
    demoted = change(TeamPlanning::Events::LevelSet, REPORT)
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, [ REPORT, TeamPlanning::Attention::LINE ] => line,
                [ REPORT, TeamPlanning::Attention::LEVEL ] => demoted }

    assert_same demoted, overloads([ priced_seat ], changes:).sole.change

    position_id = SecureRandom.uuid_v7
    report = member(REPORT).then { it.with(memberships: [ B::Membership.new(unit_id: LIVE, allocation: 1, role: nil, position_id:) ]) }
    regraded = change(TeamPlanning::Events::PositionSet, position_id)
    assert_same regraded, overloads([ priced_seat ], changes: changes.merge([ position_id, TeamPlanning::Attention::POSITION ] => regraded),
                                                     map: map(people: [ report ])).find { it.facet == "capacity" }.change

    leveled = priced_seat(id: REPORT, overloaded: false).with(own_level: true)
    assert_same demoted, overloads([ priced_seat, leveled ], changes: changes.merge([ position_id, TeamPlanning::Attention::POSITION ] => regraded),
                                                             map: map(people: [ report ])).find { it.facet == "capacity" }.change

    moved = change(TeamPlanning::Events::AssignmentSet, REPORT)
    assert_same moved, overloads([ priced_seat ], changes: changes.merge([ REPORT, TeamPlanning::Attention::ASSIGNMENT ] => moved)).sole.change
  end

  should "mark nothing for a seat no model prices as overloaded" do
    assert_empty overloads([ priced_seat(overloaded: false) ])
  end

  should "credit the placement for a place with no model when no rule the plan set decides it" do
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed }

    assert_same placed, TeamPlanning::Attention.new(map, changes, unclassified: uncovered("no_model")).call.sole.change
  end

  should "credit a later capacity rule for a place it left with no level, as a switch to a model that needs one does" do
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    switched = change(TeamPlanning::Events::RuleSet, LIVE, rule: "capacity_model", value: {})
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, switched.key => switched }

    assert_same switched, TeamPlanning::Attention.new(map, changes, unclassified: uncovered("no_level")).call.sole.change
  end

  should "credit a unit's later retirement for a place it left with no model, as it drops the rule set there" do
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    retired = change(TeamPlanning::Events::UnitRetired, RETIRED, name: "Unit", parent_id: ROOT, level_id: LEVEL)
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, retired.key => retired }

    assert_same retired, TeamPlanning::Attention.new(map, changes, unclassified: uncovered("no_model", unit_id: RETIRED)).call.sole.change
  end

  should "not credit a person's own level change for a position's place, whose level is the position's" do
    position_id = SecureRandom.uuid_v7
    placed = change(TeamPlanning::Events::AssignmentSet, PERSON)
    levelled = change(TeamPlanning::Events::LevelSet, PERSON)
    changes = { [ PERSON, TeamPlanning::Attention::ASSIGNMENT ] => placed, [ PERSON, TeamPlanning::Attention::LEVEL ] => levelled }

    assert_same placed, TeamPlanning::Attention.new(map, changes, unclassified: uncovered("no_level", position_id:)).call.sole.change
  end

  should "say which unit a succession lost, and nothing for one whose predecessor retired as it should" do
    fits = B::Succession.new(id: SecureRandom.uuid_v7, predecessor_ids: [ RETIRED ], successor_ids: [ LIVE ])
    broken = B::Succession.new(id: SecureRandom.uuid_v7, predecessor_ids: [ GONE ], successor_ids: [ RETIRED ])

    assert_empty reasons(map(successions: [ fits ]))
    assert_equal [ "It carries on from a unit no longer in this scenario", "It is carried on by a retired unit" ],
                 reasons(map(successions: [ broken ]))
  end

  should "mark a succession whose predecessor is live again" do
    assert_equal [ "It carries on from a unit that is still live" ],
                 reasons(map(successions: [ B::Succession.new(id: SecureRandom.uuid_v7, predecessor_ids: [ LIVE ], successor_ids: [ ROOT ]) ]))
  end

  should "mark someone once for each reason, however many of their places it covers" do
    places = [ RETIRED, RETIRED ].map { B::Membership.new(unit_id: it, allocation: 0.5, role: nil) }
    person = B::Member.new(id: PERSON, title: nil, level: nil, manager_id: nil, cost_centre: nil, site: nil, country: nil, fte: 1,
                           employment_type: nil, memberships: places + [ B::Membership.new(unit_id: GONE, allocation: 0.5, role: nil) ])

    assert_equal [ "Placed in a retired unit", "Placed in a unit no longer in this scenario" ], reasons(map(people: [ person ]))
  end

  should "list one subject's reasons in order, whatever order their places come in" do
    assert_equal [ "Placed in a retired unit", "Placed in a unit no longer in this scenario" ],
                 reasons(map(people: [ member(places: [ [ GONE, 0.5 ], [ RETIRED, 0.5 ] ]) ]))
  end

  should "mark a unit whose type is gone or can no longer sit under its parent's, or at the top, with its own change, and leave a gone parent to the units check" do
    team, squad, top = Array.new(3) { SecureRandom.uuid_v7 }
    taxonomy = OrgGraph::Taxonomy.new([ { level_id: LEVEL, name: "Department", parent_level_ids: [], top: true },
                                        { level_id: squad, name: "Squad", parent_level_ids: [ LEVEL ], top: false },
                                        { level_id: team, name: "Team", parent_level_ids: [ squad ], top: true } ])
    units = [ unit(ROOT, nil), unit(LIVE, ROOT).with(level_id: team), unit(top, nil).with(level_id: squad),
              unit(SecureRandom.uuid_v7, top).with(level_id: team), unit(SecureRandom.uuid_v7, RETIRED).with(level_id: team),
              unit(gone = SecureRandom.uuid_v7, ROOT).with(level_id: SecureRandom.uuid_v7),
              unit(orphan = SecureRandom.uuid_v7, RETIRED).with(level_id: SecureRandom.uuid_v7) ]
    placed = change(TeamPlanning::Events::UnitSet, LIVE, name: "Unit", parent_id: ROOT, level_id: team)
    renamed = change(TeamPlanning::Events::UnitSet, ROOT, name: "Renamed", parent_id: nil, level_id: LEVEL)
    structures = TeamPlanning::PlannedStructures.new(map(units:), taxonomies: { nil => taxonomy })
    items = TeamPlanning::Attention.new(map(units:), { [ LIVE, "unit" ] => placed, [ ROOT, "unit" ] => renamed }, structures:)
                                   .call.select { it.check == :misfits }

    assert_equal [ [ LIVE, "Doesn't fit this structure: Team can't sit under Department" ],
                   [ top, "Doesn't fit this structure: Squad can't sit at the top" ],
                   [ gone, "Doesn't fit this structure: its unit type no longer exists" ],
                   [ orphan, "Doesn't fit this structure: its unit type no longer exists" ] ].sort, items.map { [ it.subject_id, it.reason ] }
    assert_same placed, items.find { it.subject_id == LIVE }.change, "a parent's later change never breaks its child's fit"
    assert_equal [ ROOT, LIVE ], items.find { it.subject_id == LIVE }.unit_ids, "a misfit beneath its parent names the parent's unit"
    assert_equal [ top ], items.find { it.subject_id == top }.unit_ids
    assert_empty TeamPlanning::Attention.new(map(units:), {}).call.select { it.check == :misfits }, "no taxonomy checks no fit"
  end

  context "with a unit that declares its own structure" do
    setup do
      @group, @team, @squad = Array.new(3) { SecureRandom.uuid_v7 }
      @top = OrgGraph::Taxonomy.new([ { level_id: LEVEL, name: "Department", parent_level_ids: [], top: true },
                                      { level_id: @team, name: "Team", parent_level_ids: [ LEVEL ], top: false } ])
      @declared = OrgGraph::Taxonomy.new([ { level_id: @group, name: "Group", parent_level_ids: [], top: true },
                                           { level_id: @squad, name: "Squad", parent_level_ids: [ @group ], top: false } ])
    end

    should "judge the units beneath it against its structure, a child of it at that structure's top" do
      group, squad = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      units = [ unit(ROOT, nil), unit(group, ROOT).with(level_id: @group), unit(squad, group).with(level_id: @squad),
                unit(SecureRandom.uuid_v7, ROOT).with(level_id: @squad) ]

      assert_equal [ "Doesn't fit this structure: Squad can't sit at the top" ], misfits(units, ROOT => @declared)
    end

    should "raise nothing for a merge out of it into a unit of the structure above (#521)" do
      group, other, team = Array.new(3) { SecureRandom.uuid_v7 }
      units = [ unit(ROOT, nil), unit(group, ROOT).with(level_id: @group), unit(other, nil), unit(team, other).with(level_id: @team) ]
      merged = map(units:, retired_units: [ unit(RETIRED, group).with(level_id: @squad) ], people: [ member(places: [ [ team, 1 ] ]) ],
                   successions: [ B::Succession.new(id: SecureRandom.uuid_v7, predecessor_ids: [ RETIRED ], successor_ids: [ team ]) ])
      structures = TeamPlanning::PlannedStructures.new(merged, taxonomies: { nil => @top, ROOT => @declared })

      assert_empty TeamPlanning::Attention.new(merged, {}, structures:).call.select { %i[successions misfits placements].include?(it.check) }
    end

    should "mark a unit beneath it that still holds a type of the structure above" do
      stale = SecureRandom.uuid_v7
      units = [ unit(ROOT, nil), unit(stale, ROOT).with(level_id: @team) ]

      assert_equal [ "Doesn't fit this structure: its type belongs to another structure" ], misfits(units, ROOT => @declared)
    end

    should "name the type a unit would take when the structure in force copied its own" do
      units = [ unit(ROOT, nil), unit(SecureRandom.uuid_v7, ROOT).with(level_id: @team), unit(SecureRandom.uuid_v7, ROOT).with(level_id: LEVEL) ]
      structures = TeamPlanning::PlannedStructures.new(map(units:), taxonomies: { nil => @top, ROOT => @declared },
                                                                    copies: { ROOT => { @team => @group, LEVEL => @squad } })

      assert_equal [ "Doesn't fit this structure: its type belongs to another structure. Here its type would be Group",
                     "Doesn't fit this structure: its type belongs to another structure. Here its type would be Squad" ],
                   TeamPlanning::Attention.new(map(units:), {}, structures:).call.select { it.check == :misfits }.map(&:reason).sort
    end

    should "read the structure in force above a scoped plan's root from the Org Graph, and name no unit there" do
      outside, root = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      units = [ unit(root, outside).with(level_id: @group), unit(SecureRandom.uuid_v7, root).with(level_id: @squad) ]
      scoped = map(units:, retired_units: [], scope_ids: [ root ])
      structures = TeamPlanning::PlannedStructures.new(scoped, taxonomies: { nil => @top, outside => @declared },
                                                               live_parents: { outside => ROOT, ROOT => nil })

      assert_empty TeamPlanning::Attention.new(scoped, {}, structures:).call.select { it.check == :misfits }
      assert_equal outside, structures.structure_at(root)
    end
  end

  def misfits(units, declared)
    structures = TeamPlanning::PlannedStructures.new(map(units:), taxonomies: { nil => @top, **declared })
    TeamPlanning::Attention.new(map(units:), {}, structures:).call.select { it.check == :misfits }.map(&:reason)
  end

  should "mark a scoped plan's root once the plan puts it under a unit the scenario retires, but not under the unit above the scope" do
    other_root = SecureRandom.uuid_v7
    units = [ unit(ROOT, nil), unit(LIVE, RETIRED), unit(other_root, GONE) ]

    assert_equal [ "Its parent is a retired unit" ], reasons(map(units:, scope_ids: [ LIVE, other_root, RETIRED ]))
  end

  should "mark a scoped plan's root once the covered unit the plan put it under leaves the scenario" do
    covered_gone, outside = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    units = [ unit(ROOT, nil), unit(LIVE, covered_gone) ]
    scoped = map(units:, retired_units: [], scope_ids: [ LIVE ], cut_unit_ids: Set[outside])

    assert_equal [ "Its parent is a unit no longer in this scenario" ],
                 TeamPlanning::Attention.new(scoped, {}, base_parents: { LIVE => outside }).call.map(&:reason)
  end

  should "never judge a scoped plan's root under its baseline parent, though the Org Graph no longer has it, nor under another outside unit" do
    gone_outside, other_outside = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    kept = map(units: [ unit(ROOT, nil), unit(LIVE, gone_outside) ], retired_units: [], scope_ids: [ LIVE ])
    moved = map(units: [ unit(ROOT, nil), unit(LIVE, other_outside) ], retired_units: [], scope_ids: [ LIVE ], cut_unit_ids: Set[other_outside])

    assert_empty TeamPlanning::Attention.new(kept, {}, base_parents: { LIVE => gone_outside }).call
    assert_empty TeamPlanning::Attention.new(moved, {}, base_parents: { LIVE => gone_outside }).call
  end

  should "tell a retired unit from one no longer in the scenario" do
    units = [ unit(ROOT, nil), unit(LIVE, GONE) ]
    person = B::Member.new(id: PERSON, title: nil, level: nil, manager_id: nil, cost_centre: nil, site: nil, country: nil, fte: 1,
                           employment_type: nil, memberships: [ B::Membership.new(unit_id: GONE, allocation: 1, role: nil) ])

    assert_equal [ "Placed in a unit no longer in this scenario", "Its parent is a unit no longer in this scenario" ],
                 reasons(map(units:, people: [ person ]))
  end

  should "name the change that broke a subject no scenario changed, and none when nothing explains it" do
    retired = change(TeamPlanning::Events::UnitRetired, RETIRED, name: "Unit", parent_id: ROOT, level_id: LEVEL)
    orphan = unit(SecureRandom.uuid_v7, RETIRED)

    assert_equal [ retired ], TeamPlanning::Attention.new(map(units: [ unit(ROOT, nil), orphan ]), { retired.key => retired }).call.map(&:change)
    assert_equal [ nil ], TeamPlanning::Attention.new(map(units: [ unit(ROOT, nil), orphan ]), {}).call.map(&:change)
  end

  should "name the later of two retirements behind one reason" do
    other = SecureRandom.uuid_v7
    first, last = [ RETIRED, other ].map { change(TeamPlanning::Events::UnitRetired, it, name: "Unit", parent_id: ROOT, level_id: LEVEL) }
    changes = { first.key => first, last.key => last }
    person = B::Member.new(id: PERSON, title: nil, level: nil, manager_id: nil, cost_centre: nil, site: nil, country: nil, fte: 1,
                           employment_type: nil,
                           memberships: [ RETIRED, other ].map { B::Membership.new(unit_id: it, allocation: 0.5, role: nil) })
    succession = B::Succession.new(id: SecureRandom.uuid_v7, predecessor_ids: [], successor_ids: [ RETIRED, other ])
    retired_units = [ unit(RETIRED, ROOT), unit(other, ROOT) ]

    assert_equal [ last, last ],
                 TeamPlanning::Attention.new(map(retired_units:, people: [ person ], successions: [ succession ]), changes).call.map(&:change)
  end

  should "read a small overfill at the precision open FTE keeps" do
    position = B::Position.new(id: SecureRandom.uuid_v7, role_id: nil, level_id: LEVEL, unit_id: LIVE, fte: 1.0, basis: "new",
                               role_name: nil, level_name: nil)
    person = B::Member.new(id: PERSON, title: nil, level: nil, manager_id: nil, cost_centre: nil, site: nil, country: nil, fte: 1,
                           employment_type: nil,
                           memberships: [ B::Membership.new(unit_id: LIVE, allocation: 1.004, role: nil, position_id: position.id) ])

    assert_equal [ "Overfilled by 0.004 FTE", "Over-allocated, at 100.4%" ], reasons(map(positions: [ position ], people: [ person ]))
  end

  should "read why someone off the map can't be placed" do
    assert_equal [ "Placed, but has left" ], reasons(map(unresolved: [ B::Unresolved.new(person_id: PERSON, why: B::Unresolved::LEFT) ]))
  end
  should "mark someone placed nowhere, over or under 100%, and never read an unknown total as under" do
    assert_equal [ "Placed nowhere" ], reasons(map(people: [ member(places: []) ]))
    assert_equal [ "Under-allocated, at 50%" ], reasons(map(people: [ member(places: [ [ LIVE, 0.5 ] ]) ]))
    assert_equal [ "Over-allocated, at 150%" ], reasons(map(people: [ member(places: [ [ LIVE, 1 ], [ ROOT, 0.5 ] ]) ]))
    assert_empty reasons(map(people: [ member(places: [ [ LIVE, 0.5 ], [ ROOT, nil ] ]) ]))
  end

  should "name the retirement that left someone under-allocated" do
    retired = change(TeamPlanning::Events::UnitRetired, RETIRED, name: "Unit", parent_id: ROOT, level_id: LEVEL)
    items = TeamPlanning::Attention.new(map(people: [ member(places: [ [ LIVE, 0.5 ], [ RETIRED, 0.5 ] ]) ]), { retired.key => retired }).call

    assert_equal [ [ "Placed in a retired unit", retired ], [ "Under-allocated, at 50%", retired ] ], items.map { [ it.reason, it.change ] }
  end

  should "mark someone the Org Graph has had leave once, placed or not, unless the plan has them leave" do
    leaver = member
    assert_equal [ "Placed, but has since left" ], TeamPlanning::Attention.new(map(people: [ leaver ]), {}, left_ids: [ PERSON ]).call.map(&:reason)
    assert_equal [ "Has since left" ], TeamPlanning::Attention.new(map(people: [ member(places: []) ]), {}, left_ids: [ PERSON ]).call.map(&:reason)
    assert_equal [ "Placed, but has since left" ],
                 TeamPlanning::Attention.new(map(people: [ member(places: [ [ LIVE, 0.5 ] ]) ]), {}, left_ids: [ PERSON ]).call.map(&:reason)

    leaving = leaver.with(departure: { leaves_in_id: ROOT, position_id: nil })
    assert_empty TeamPlanning::Attention.new(map(people: [ leaving ]), {}, left_ids: [ PERSON ]).call
  end

  should "mark someone whose manager the Org Graph has had leave, even when the plan has the manager leave" do
    report = member(SecureRandom.uuid_v7, manager_id: PERSON)
    assert_equal [ [ PERSON, "Placed, but has since left" ], [ report.id, "Their manager has since left" ] ],
                 TeamPlanning::Attention.new(map(people: [ member, report ]), {}, left_ids: [ PERSON ]).call.map { [ it.subject_id, it.reason ] }

    leaving = member.with(departure: { leaves_in_id: ROOT, position_id: nil })
    assert_equal [ [ report.id, "Their manager has since left" ] ],
                 TeamPlanning::Attention.new(map(people: [ leaving, report ]), {}, left_ids: [ PERSON ]).call.map { [ it.subject_id, it.reason ] }
  end

  should "mark a contributor with no manager, but not the head of the tree" do
    other = SecureRandom.uuid_v7
    assert_equal [ [ other, "reporting_line", "Has no manager" ] ],
                 TeamPlanning::Attention.new(map(people: [ member, member(other) ]), {}).call.map { it.to_h.values_at(:subject_id, :facet, :reason) }
  end

  should "name the move that took someone off the head of the tree" do
    head, other = Array.new(2) { SecureRandom.uuid_v7 }
    units = [ unit(ROOT, nil), unit(LIVE, ROOT), B::Unit.new(id: head, name: "Unit", parent_id: ROOT, level_id: LEVEL, owner_ids: [ other ]) ]
    moved = change(TeamPlanning::Events::UnitSet, head, name: "Unit", parent_id: ROOT, level_id: LEVEL)

    assert_equal [ [ other, "Has no manager", moved ] ],
                 TeamPlanning::Attention.new(map(units:, people: [ member, member(other) ]), { moved.key => moved }).call.map { [ it.subject_id, it.reason, it.change ] }
  end

  should "count a manager who owns the unit above as sharing one, and mark one who shares none" do
    team, far = Array.new(2) { SecureRandom.uuid_v7 }
    units = [ unit(ROOT, nil), unit(LIVE, ROOT), unit(team, LIVE), unit(far, ROOT) ]
    lead = member(SecureRandom.uuid_v7, places: [ [ LIVE, 1 ] ], manager_id: PERSON)
    report = member(SecureRandom.uuid_v7, places: [ [ team, 1 ] ], manager_id: lead.id)
    stray = member(SecureRandom.uuid_v7, places: [ [ far, 1 ] ], manager_id: lead.id)

    assert_equal [ "Their manager shares no unit with them" ], reasons(map(units:, people: [ member, lead, report, stray ]))
  end

  should "name the manager's own change when it is the one that moved them away" do
    far = SecureRandom.uuid_v7
    lead = member(SecureRandom.uuid_v7, places: [ [ far, 1 ] ], manager_id: PERSON)
    report = member(SecureRandom.uuid_v7, manager_id: lead.id)
    line = change(TeamPlanning::Events::ReportingLineSet, report.id, manager_id: lead.id)
    moved = change(TeamPlanning::Events::AssignmentSet, lead.id, memberships: [])

    items = TeamPlanning::Attention.new(map(units: [ unit(ROOT, nil), unit(LIVE, ROOT), unit(far, ROOT) ], people: [ member, lead, report ]),
                                        { line.key => line, moved.key => moved }).call
    assert_equal [ [ report.id, moved ] ], items.select { it.facet == "reporting_line" }.map { [ it.subject_id, it.change ] }
  end

  should "name the unit change that moved a report's team away from their manager" do
    team, far = Array.new(2) { SecureRandom.uuid_v7 }
    lead = member(SecureRandom.uuid_v7, manager_id: PERSON)
    report = member(SecureRandom.uuid_v7, places: [ [ team, 1 ] ], manager_id: lead.id)
    moved = change(TeamPlanning::Events::UnitSet, team, name: "Unit", parent_id: far, level_id: LEVEL)

    items = TeamPlanning::Attention.new(map(units: [ unit(ROOT, nil), unit(LIVE, ROOT), unit(far, ROOT), unit(team, far) ], people: [ member, lead, report ]),
                                        { moved.key => moved }).call
    assert_equal [ [ report.id, moved ] ], items.select { it.facet == "reporting_line" }.map { [ it.subject_id, it.change ] }
  end

  should "name the manager's departure, not a later rename of the report's unit" do
    report = member(SecureRandom.uuid_v7, manager_id: PERSON)
    left = change(TeamPlanning::Events::DepartureSet, PERSON, leaves_in_id: ROOT)
    renamed = change(TeamPlanning::Events::UnitSet, LIVE, name: "Renamed", parent_id: ROOT, level_id: LEVEL)

    items = TeamPlanning::Attention.new(map(people: [ member.with(departure: { leaves_in_id: ROOT, position_id: nil }), report ]),
                                        { left.key => left, renamed.key => renamed }, left_ids: [ PERSON ]).call
    assert_equal [ [ report.id, left ] ], items.map { [ it.subject_id, it.change ] }
  end

  should "name the move of the position a manager sits in when it parts them from a report" do
    far = SecureRandom.uuid_v7
    seat = B::Position.new(id: SecureRandom.uuid_v7, role_id: nil, level_id: LEVEL, unit_id: far, fte: 1.0, basis: "new",
                           role_name: nil, level_name: nil)
    lead = member(SecureRandom.uuid_v7, places: [], manager_id: PERSON)
      .then { it.with(memberships: [ B::Membership.new(unit_id: far, allocation: 1, role: nil, position_id: seat.id) ]) }
    report = member(SecureRandom.uuid_v7, manager_id: lead.id)
    moved = change(TeamPlanning::Events::PositionSet, seat.id, role_id: nil, level_id: LEVEL, unit_id: far, fte: 1.0, basis: "new")

    items = TeamPlanning::Attention.new(map(units: [ unit(ROOT, nil), unit(LIVE, ROOT), unit(far, ROOT) ], positions: [ seat ],
                                            people: [ member, lead, report ]), { moved.key => moved }).call
    assert_equal [ [ report.id, moved ] ], items.select { it.facet == "reporting_line" }.map { [ it.subject_id, it.change ] }
  end

  should "mark a manager or a manager's position that is no longer in the scenario" do
    position = B::Position.new(id: SecureRandom.uuid_v7, role_id: nil, level_id: LEVEL, unit_id: ROOT, fte: 1.0, basis: "new",
                               role_name: nil, level_name: nil, target_start: Date.new(2027, 1, 1))
    under_seat = member(SecureRandom.uuid_v7, manager_position_id: position.id)
    elsewhere = member(SecureRandom.uuid_v7, places: [ [ ROOT, 1 ] ], manager_position_id: position.id)
    assert_empty reasons(map(positions: [ position ], people: [ member, under_seat, elsewhere ]))

    away = position.with(unit_id: LIVE)
    assert_equal [ "Their manager's position shares no unit with them" ], reasons(map(positions: [ away ], people: [ member, elsewhere ]))
    assert_equal [ "In a retired unit" ], reasons(map(positions: [ position.with(unit_id: RETIRED) ], people: [ member, elsewhere ]))

    orphans = [ member(SecureRandom.uuid_v7, manager_id: SecureRandom.uuid_v7), member(SecureRandom.uuid_v7, manager_position_id: SecureRandom.uuid_v7) ]
    assert_equal [ "Their manager is no longer in this scenario", "Their manager's position is no longer in this scenario" ].sort,
                 reasons(map(people: [ member, *orphans ])).sort
  end
end
