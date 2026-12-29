# frozen_string_literal: true

require "test_helper"

class TeamPlanning::DriftTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM
  BASE_ON = Date.new(2026, 3, 2)

  # Test-only kinds standing in for those 3.3 to 3.7 add: one fact, and the
  # placement list, which every membership change moves as a whole.
  class TitleSet < TeamPlanning::Events::Change
    def self.facet = "title"
    def self.apply_to(map, _data) = map
    def self.subject_moved_by(change) = (change.person_id if change.kind == :fact_changed && change.fact == "title")
  end

  class PlacementsSet < TeamPlanning::Events::Change
    PLACEMENT_KINDS = %i[membership_started membership_ended membership_changed moved].freeze

    def self.facet = "placements"
    def self.apply_to(map, _data) = map
    def self.subject_moved_by(change) = (change.person_id if PLACEMENT_KINDS.include?(change.kind))
  end

  setup do
    @tenant = create(:tenant)
    @org = OrgGraph::CommandHandler.new(actor: SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @squads = squads = SecureRandom.uuid_v7
    @payments, @platform = Array.new(2) { SecureRandom.uuid_v7 }

    travel_to Time.utc(2026, 2, 1, 9)
    as_tenant do
      @ada = create(:person, tenant: @tenant, name: "Ada Quill")
      @brook = create(:person, tenant: @tenant, name: "Brook Tamsin")
      structure.define_taxonomy([ { level_id: squads, name: "Squad" } ], effective_on: "2026-01-01")
      structure.create_unit(@payments, "Payments", level_id: squads, effective_on: "2026-01-01")
      structure.create_unit(@platform, "Platform", level_id: squads, effective_on: "2026-01-01")
      [ @ada, @brook ].each do
        @org.record_person(it.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "employed", title: "Engineer")
        @org.set_membership(it.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
      end

      @planner = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @plan_id = SecureRandom.uuid_v7
      handler.create_plan(@plan_id, name: "Next year", base_on: BASE_ON)
      @q1 = SecureRandom.uuid_v7.tap { handler.fork_scenario(@plan_id, it, parent_id: @plan_id, relation: "then", name: "Q1", ends_on: "2026-06-30") }
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def handler(as = @planner) = TeamPlanning::CommandHandler.new(actor: context_for(as))

  def plan(kind, subject, scenario_id = @q1, **end_state)
    as_tenant { handler.set_change(@plan_id, kind, scenario_id:, subject_id: subject.id, end_state:) }
  end

  def on(time, &) = travel_to(time) { as_tenant(&) }

  def drift(as: @planner, today: Date.new(2026, 4, 1))
    as_tenant { TeamPlanning::Drift.new(context: context_for(as), plan: TeamPlanningPlan.find(@plan_id), today:).call }
  end

  def kinds(report) = report.changes.map { [ it.change.kind, it.change.person_id ] }

  def event_store = Rails.configuration.event_store

  def add_hub
    SecureRandom.uuid_v7.tap { |hub| as_tenant { @admin.create_unit(hub, "Hub", level_id: @pod, parent_id: @platform, effective_on: "2026-02-01") } }
  end

  # A move held across a withdrawal, written straight into the stream as the
  # command writes it: the move, then each carried unit's type change on its
  # day and on each boundary day, each naming the move. Those in `apart` name
  # no move, as a separate write in the same request would.
  def publish_move_held_across(unit_id, on:, boundaries:, into: nil, out_of: nil, carried: [ unit_id, @cards ], apart: [])
    moved_by_id = @planner.person.id
    from, to = out_of ? [ @pod, @squads ] : [ @squads, @pod ]
    move = OrgGraph::Events::UnitMoved.new(data: { unit_id:, parent_id: into, previous_parent_id: out_of, provider: "espalia", effective_on: on,
                                                   moved_by_id:, conversion: { from => to }, structure_left_id: out_of, structure_joined_id: into })
    retype = lambda do |id, from, to, day, move_id = move.event_id|
      OrgGraph::Events::UnitKindChanged.new(data: { unit_id: id, level_id: to, previous_level_id: from, provider: "espalia",
                                                    effective_on: day, kind_changed_by_id: moved_by_id, **({ move_id: } if move_id) })
    end
    events = [
      move,
      *carried.map { retype.(it, from, to, on) },
      *boundaries.flat_map { |day, (from, to)| carried.map { retype.(it, from, to, day) } },
      *apart.map { |id, from, to, day| retype.(id, from, to, day, nil) }
    ]
    event_store.with_metadata(tenant_id: @tenant.id, correlation_id: SecureRandom.uuid_v7, timestamp: Time.now.utc) do
      event_store.publish(events, stream_name: EventStreamNaming.org_structure_stream)
    end
  end

  should "read what the Org Graph learned from the base date on, and leave out what the baseline already held" do
    on(Time.utc(2026, 3, 1, 12)) { @org.change_title(@ada.id, "Senior Engineer", **ESPALIA, effective_on: "2026-03-01") }
    on(Time.utc(2026, 3, 2, 8)) { @org.change_title(@brook.id, "Senior Engineer", **ESPALIA, effective_on: "2026-03-02") }

    report = drift
    assert_equal [ Date.new(2026, 3, 1), Date.new(2026, 4, 1) ], [ report.from, report.to ]
    assert_equal [ [ :fact_changed, @brook.id ] ], kinds(report)
  end

  should "show a backdated correction learned since the base, with the day it took effect" do
    on(Time.utc(2026, 3, 10, 9)) { @org.change_title(@ada.id, "Staff Engineer", **ESPALIA, effective_on: "2026-02-15") }

    change = drift.changes.sole
    assert_equal [ Date.new(2026, 2, 15), { "title" => "Engineer" }, [] ], [ change.change.effective_on, change.change.before, change.outside ]
  end

  should "say which of the plan's changes a drift meets, in every scenario that holds one" do
    plan(TitleSet, @ada, @plan_id, title: "Lead Engineer")
    plan(TitleSet, @ada, title: "Senior Engineer")
    plan(TitleSet, @ada, title: "Staff Engineer")
    plan(TitleSet, @brook, title: "Senior Engineer")
    on(Time.utc(2026, 3, 10, 9)) { @org.change_title(@ada.id, "Principal Engineer", **ESPALIA, effective_on: "2026-03-10") }

    meets = drift.changes.sole.meets
    assert_equal [ [ @plan_id, "title", @ada.id ], [ @q1, "title", @ada.id ] ], meets.map { [ it.scenario_id, it.facet, it.subject_id ] }
    staff = as_tenant { TeamPlanning::Repository.new.load_plan(@plan_id).changes_in(@q1).select { it.data[:subject_id] == @ada.id }.last }
    assert_equal staff.event_id, meets.last.change_id, "the scenario's latest change for the facet"
  end

  should "meet no planned change in a facet the drift doesn't move" do
    plan(TitleSet, @ada, title: "Senior Engineer")
    on(Time.utc(2026, 3, 10, 9)) { @org.set_membership(@ada.id, @platform, **ESPALIA, effective_on: "2026-03-10", allocation: 0.5) }

    assert_empty drift.changes.sole.meets
  end

  should "meet a planned placement list as a whole when one placement moves" do
    plan(PlacementsSet, @ada, placements: [ { unit_id: @payments, allocation: 0.5 }, { unit_id: @platform, allocation: 0.5 } ])
    on(Time.utc(2026, 3, 10, 9)) { @org.move_membership(@brook.id, @payments, @platform, effective_on: "2026-03-10") }
    on(Time.utc(2026, 3, 11, 9)) { @org.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-03-11", allocation: 0.8) }

    report = drift
    assert_equal [ [ :moved, @brook.id ], [ :membership_changed, @ada.id ] ], kinds(report)
    assert_equal [ [], [ "placements" ] ], report.changes.map { it.meets.map(&:facet) }
  end

  should "meet a planned retirement when the Org Graph retires the unit, and no planned succession" do
    as_tenant do
      handler.set_change(@plan_id, TeamPlanning::Events::UnitRetired, scenario_id: @q1, subject_id: @platform,
                                                                       end_state: { name: "Platform", parent_id: nil, level_id: @squads })
      handler.set_change(@plan_id, TeamPlanning::Events::UnitSuccessionSet, scenario_id: @q1, subject_id: SecureRandom.uuid_v7,
                                                                            end_state: { predecessor_ids: [ @platform ], successor_ids: [ @payments ] })
    end
    on(Time.utc(2026, 3, 10, 9)) do
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM).record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @platform ], successor_ids: [ @payments ],
                                                                                                 effective_on: "2026-03-10", retire_predecessors: true)
    end

    met = drift.changes.flat_map(&:meets)
    assert_equal [ [ @platform, "unit" ] ], met.map { [ it.subject_id, it.facet ] }
  end

  should "meet a planned retirement when the Org Graph merges the unit into another structure (#521)" do
    cards, pod = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    as_tenant do
      structure.set_kind_parents(@squads, parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
      structure.create_unit(cards, "Cards", level_id: @squads, parent_id: @payments, effective_on: "2026-01-01")
      handler.set_change(@plan_id, TeamPlanning::Events::UnitRetired, scenario_id: @q1, subject_id: cards,
                                                                       end_state: { name: "Cards", parent_id: @payments, level_id: @squads })
    end
    on(Time.utc(2026, 3, 5, 9)) do
      OrgGraph::StructureCommandHandler.new(actor: context_for(@planner))
                                       .declare_structure(@payments, levels: [ { level_id: pod, name: "Pod" } ], conversion: { @squads => pod }, effective_on: "2026-03-05")
    end
    on(Time.utc(2026, 3, 10, 9)) do
      structure.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ cards ], successor_ids: [ @platform ],
                                                        effective_on: "2026-03-10", retire_predecessors: true)
    end

    met = drift.changes.flat_map(&:meets)
    assert_equal [ [ cards, "unit" ] ], met.map { [ it.subject_id, it.facet ] }
  end

  should "show a change the Org Graph learned before the base and no longer believes as withdrawn" do
    plan(PlacementsSet, @ada, placements: [ { unit_id: @platform, allocation: 1.0 } ])
    on(Time.utc(2026, 2, 20, 9)) { @org.move_membership(@ada.id, @payments, @platform, effective_on: "2026-03-15") }
    on(Time.utc(2026, 3, 10, 9)) do
      OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back(OrgUnitActivity.for_unit(@platform).first)
    end

    withdrawn = drift.changes.sole
    assert_equal [ :moved, Date.new(2026, 3, 15), true ], withdrawn.change.to_h.values_at(:kind, :effective_on, :withdrawn)
    assert_equal [ "placements" ], withdrawn.meets.map(&:facet), "it still says which planned change it meets"
  end

  should "mark a change applied from this plan, and not one from another plan or a direct edit" do
    other_plan = SecureRandom.uuid_v7
    on(Time.utc(2026, 3, 10, 9)) do
      @org.change_title(@ada.id, "Senior Engineer", **ESPALIA, effective_on: "2026-03-10", plan_id: @plan_id, plan_change_id: SecureRandom.uuid_v7)
      @org.change_title(@brook.id, "Senior Engineer", **ESPALIA, effective_on: "2026-03-10", plan_id: other_plan, plan_change_id: SecureRandom.uuid_v7)
    end
    on(Time.utc(2026, 3, 11, 9)) { @org.change_title(@brook.id, "Staff Engineer", **ESPALIA, effective_on: "2026-03-11") }

    assert_equal [ true, false, false ], drift.changes.map(&:from_plan)
  end

  should "name a unit a scoped plan will cover once it is created after today, and no unit created outside it (#472)" do
    hub, desk = Array.new(2) { SecureRandom.uuid_v7 }
    scoped = SecureRandom.uuid_v7
    admin = OrgGraph::StructureCommandHandler.new(actor: context_for(@planner))
    as_tenant do
      admin.set_kind_parents(@squads, parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
      handler.create_plan(scoped, name: "Payments next year", base_on: BASE_ON, unit_ids: [ @payments ])
    end
    on(Time.utc(2026, 3, 5, 9)) do
      admin.create_unit(hub, "Hub", level_id: @squads, parent_id: @payments, effective_on: "2026-04-20")
      admin.create_unit(desk, "Desk", level_id: @squads, parent_id: @platform, effective_on: "2026-04-20")
    end
    report = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(scoped), today: Date.new(2026, 4, 1)).call }

    assert_equal [ [ :unit_created, hub ] ], report.changes.map { [ it.change.kind, it.change.unit_id ] }
    assert_equal "Hub", report.names[hub]
    assert_not_includes report.names.keys, desk
  end

  should "name a unit the plan covers today by its last name inside, once a change after today moves it out and renames it" do
    hub = SecureRandom.uuid_v7
    scoped = SecureRandom.uuid_v7
    admin = OrgGraph::StructureCommandHandler.new(actor: context_for(@planner))
    as_tenant do
      admin.set_kind_parents(@squads, parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
      admin.create_unit(hub, "Hub", level_id: @squads, parent_id: @payments, effective_on: "2026-01-01")
      handler.create_plan(scoped, name: "Payments next year", base_on: BASE_ON, unit_ids: [ @payments ])
    end
    on(Time.utc(2026, 3, 5, 9)) do
      admin.move_unit(hub, @platform, effective_on: "2026-04-20")
      admin.rename_unit(hub, "Ledger Ops", effective_on: "2026-04-25")
    end
    report = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(scoped), today: Date.new(2026, 4, 1)).call }

    assert_equal [ [ :unit_moved, hub ] ], report.changes.map { [ it.change.kind, it.change.unit_id ] }
    assert_equal "Hub", report.names[hub]
  end

  should "name a unit by its last name inside once changes known at the base, past the window's last, move it out and rename it" do
    hub = SecureRandom.uuid_v7
    scoped = SecureRandom.uuid_v7
    admin = OrgGraph::StructureCommandHandler.new(actor: context_for(@planner))
    on(Time.utc(2026, 2, 1, 9)) do
      admin.set_kind_parents(@squads, parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
      admin.create_unit(hub, "Hub", level_id: @squads, parent_id: @payments, effective_on: "2026-01-01")
    end
    on(Time.utc(2026, 3, 1, 9)) do
      admin.move_unit(hub, @platform, effective_on: "2026-05-20")
      admin.rename_unit(hub, "Ledger Ops", effective_on: "2026-05-25")
    end
    as_tenant { handler.create_plan(scoped, name: "Payments next year", base_on: BASE_ON, unit_ids: [ @payments ]) }
    on(Time.utc(2026, 3, 5, 9)) { admin.add_unit_owner(hub, @ada.id, effective_on: "2026-03-10") }
    report = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(scoped), today: Date.new(2026, 4, 1)).call }

    assert_equal [ [ :owner_added, hub ] ], report.changes.map { [ it.change.kind, it.change.unit_id ] }
    assert_equal "Hub", report.names[hub]
  end

  should "name a unit that moves into the plan and later leaves by the name it had inside" do
    field = SecureRandom.uuid_v7
    scoped = SecureRandom.uuid_v7
    admin = OrgGraph::StructureCommandHandler.new(actor: context_for(@planner))
    on(Time.utc(2026, 2, 1, 9)) do
      admin.set_kind_parents(@squads, parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
      admin.create_unit(field, "Field", level_id: @squads, parent_id: @platform, effective_on: "2026-01-01")
    end
    as_tenant { handler.create_plan(scoped, name: "Payments next year", base_on: BASE_ON, unit_ids: [ @payments ]) }
    on(Time.utc(2026, 3, 5, 9)) do
      admin.move_unit(field, @payments, effective_on: "2026-03-10")
      admin.move_unit(field, @platform, effective_on: "2026-05-01")
    end
    report = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(scoped), today: Date.new(2026, 4, 1)).call }

    assert_includes report.changes.map { [ it.change.kind, it.change.unit_id ] }, [ :unit_moved, field ]
    assert_equal "Field", report.names[field]
  end

  context "a structure declared and withdrawn since the base" do
    setup do
      @cards, @wallet = Array.new(2) { SecureRandom.uuid_v7 }
      @pod = SecureRandom.uuid_v7
      structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
      as_tenant do
        structure.set_kind_parents(@squads, parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
        structure.create_unit(@cards, "Cards", level_id: @squads, parent_id: @payments, effective_on: "2026-01-01")
        structure.create_unit(@wallet, "Wallet", level_id: @squads, parent_id: @payments, effective_on: "2026-01-01")
      end
      admin = OrgGraph::StructureCommandHandler.new(actor: context_for(@planner))
      on(Time.utc(2026, 3, 5, 9)) do
        admin.declare_structure(@payments, levels: [ { level_id: @pod, name: "Pod" } ], conversion: { @squads => @pod }, effective_on: "2026-03-05")
      end
      on(Time.utc(2026, 3, 9, 9)) { admin.withdraw_structure(@payments, conversion: { @pod => @squads }, effective_on: "2026-03-09") }
    end

    should "read each as one change naming the declaring unit and every unit it retyped, keyed by its cause" do
      report = drift
      items = report.changes.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }

      assert_equal [ [ :structure_declared, @payments, [ @cards, @wallet ].sort ], [ :structure_withdrawn, @payments, [ @cards, @wallet ].sort ] ], items
      assert_equal report.changes.map { it.change.event_id }, drift.changes.map { it.change.event_id }
      written = event_store.read.of_type(OrgGraph::Events::TaxonomyDefined).to_a.last(2)
      assert_equal written.map(&:event_id), report.changes.map { it.change.event_id }
      assert_equal written.map { it.metadata[:correlation_id] }, report.changes.map { it.group.cause_id }
      assert_equal "Payments", report.names[@payments]
    end

    should "hold nothing on the grouped change but what a structure change says" do
      declared = drift.changes.first

      assert_equal({ kind: :structure_declared, effective_on: Date.new(2026, 3, 5), learned_at: Time.utc(2026, 3, 5, 9),
                     person_id: nil, unit_id: @payments, from_unit_id: nil, succession_id: nil, fact: nil, before: nil, after: nil,
                     provider: "espalia", event_id: event_store.read.of_type(OrgGraph::Events::TaxonomyDefined).to_a[-2].event_id,
                     withdrawn: false }, declared.change.to_h)
    end
  end

  context "a move between structures since the base" do
    setup do
      @cards, @ledger, @tab = Array.new(3) { SecureRandom.uuid_v7 }
      @pod, @tribe = Array.new(2) { SecureRandom.uuid_v7 }
      @admin = OrgGraph::StructureCommandHandler.new(actor: context_for(@planner))
      as_tenant do
        @admin.set_kind_parents(@squads, parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
        @admin.add_level(@tribe, "Tribe", parent_ids: [ @squads ], top: true, effective_on: "2026-01-01")
        @admin.create_unit(@cards, "Cards", level_id: @squads, parent_id: @payments, effective_on: "2026-01-01")
        @admin.create_unit(@ledger, "Ledger", level_id: @squads, effective_on: "2026-01-01")
        @admin.create_unit(@tab, "Tab", level_id: @squads, parent_id: @ledger, effective_on: "2026-01-01")
        @admin.declare_structure(@platform, levels: [ { level_id: @pod, name: "Pod", parent_level_ids: [ @pod ], top: true } ],
                                            conversion: {}, effective_on: "2026-02-01")
      end
    end

    should "read a move in and a move out each as one change, naming both sides and the units it retyped" do
      on(Time.utc(2026, 3, 5, 9)) { @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }) }
      on(Time.utc(2026, 3, 9, 9)) { @admin.move_unit(@payments, nil, effective_on: "2026-03-09", conversion: { @pod => @squads }) }
      report = drift

      assert_equal [ [ :moved_between_structures, @payments, { "structure_unit_id" => nil }, { "structure_unit_id" => @platform }, [ @cards, @payments ].sort ],
                     [ :moved_between_structures, @payments, { "structure_unit_id" => @platform }, { "structure_unit_id" => nil }, [ @cards, @payments ].sort ] ],
                   report.changes.map { [ it.change.kind, it.change.unit_id, it.change.before, it.change.after, it.group.unit_ids.sort ] }
      moves = event_store.read.of_type(OrgGraph::Events::UnitMoved).to_a.last(2)
      assert_equal moves.map(&:event_id), report.changes.map { it.change.event_id }
      assert_equal moves.map { it.metadata[:correlation_id] }, report.changes.map { it.group.cause_id }
      assert_equal "Platform", report.names[@platform]
    end

    should "keep a type change written in the same request, but apart from the move, its own" do
      on(Time.utc(2026, 3, 5, 9)) do
        event_store.with_metadata(correlation_id: "one-request") do
          @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod })
          @admin.change_unit_kind(@tab, @tribe, effective_on: "2026-03-05")
        end
      end

      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ], [ :unit_kind_changed, @tab, nil ] ],
                   drift.changes.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "keep one row for each structure declared in one request, each counting its own units" do
      lane, slot = Array.new(2) { SecureRandom.uuid_v7 }
      on(Time.utc(2026, 3, 5, 9)) do
        event_store.with_metadata(correlation_id: "one-request") do
          @admin.declare_structure(@payments, levels: [ { level_id: lane, name: "Lane" } ], conversion: { @squads => lane }, effective_on: "2026-03-05")
          @admin.declare_structure(@ledger, levels: [ { level_id: slot, name: "Slot" } ], conversion: { @squads => slot }, effective_on: "2026-03-05")
        end
      end

      report = drift
      assert_equal [ [ :structure_declared, @payments, [ @cards ] ], [ :structure_declared, @ledger, [ @tab ] ] ].sort,
                   report.changes.map { [ it.change.kind, it.change.unit_id, it.group.unit_ids ] }.sort
      assert_equal 2, report.changes.map { it.change.event_id }.uniq.size
    end

    should "read a unit that moved out of the plan as leaving it, and fold nothing" do
      scoped = SecureRandom.uuid_v7
      as_tenant { handler.create_plan(scoped, name: "Payments next year", base_on: BASE_ON, unit_ids: [ @payments ]) }
      on(Time.utc(2026, 3, 5, 9)) { @admin.move_unit(@cards, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }) }
      report = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(scoped), today: Date.new(2026, 4, 1)).call }

      moved = report.changes.sole
      assert_equal [ :unit_moved, @cards, nil ], [ moved.change.kind, moved.change.unit_id, moved.group ]
      assert_includes moved.outside, "after"
    end

    should "fold each write of one cause, though another request wrote between them" do
      on(Time.utc(2026, 3, 5, 9)) do
        event_store.with_metadata(correlation_id: "one-cause") { @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }) }
        @admin.rename_unit(@tab, "Tabs", effective_on: "2026-03-05")
        event_store.with_metadata(correlation_id: "one-cause") { @admin.move_unit(@ledger, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }) }
      end

      folds = drift.changes.select { it.change.kind == :moved_between_structures }
      assert_equal [ [ @ledger, [ @ledger, @tab ].sort ], [ @payments, [ @cards, @payments ].sort ] ].sort,
                   folds.map { [ it.change.unit_id, it.group.unit_ids.sort ] }.sort
      assert_empty drift.changes.select { it.change.kind == :unit_kind_changed }
    end

    should "keep the mover named and hide the side before the base of a move dated before it" do
      scoped = SecureRandom.uuid_v7
      as_tenant { handler.create_plan(scoped, name: "Payments next year", base_on: BASE_ON, unit_ids: [ @payments, @platform ]) }
      on(Time.utc(2026, 3, 5, 9)) { @admin.move_unit(@payments, @platform, effective_on: "2026-02-15", conversion: { @squads => @pod }) }

      moved = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(scoped), today: Date.new(2026, 4, 1)).call }.changes.sole
      assert_equal [ :moved_between_structures, @payments, nil, { "structure_unit_id" => @platform } ],
                   [ moved.change.kind, moved.change.unit_id, moved.change.before, moved.change.after ]
      assert_includes moved.outside, "before"
    end

    should "fold a type change a move holds across a withdrawal into the move, naming each unit once (#745)" do
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @squads }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) { publish_move_held_across(@payments, into: @platform, on: "2026-03-05", boundaries: { "2026-03-09" => [ @pod, @squads ] }) }

      moved = drift.changes.select { it.change.kind != :structure_withdrawn }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids ] }
      assert_equal Date.new(2026, 3, 5), moved.first.change.effective_on
    end

    should "fold the type changes a move holds across a withdrawal and a re-declaration into the move (#745)" do
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @squads }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 20, 9)) do
        @admin.declare_structure(@platform, levels: [ { level_id: @pod, name: "Pod", parent_level_ids: [ @pod ], top: true } ],
                                            conversion: { @squads => @pod }, effective_on: "2026-03-20")
      end
      on(Time.utc(2026, 3, 21, 9)) do
        publish_move_held_across(@payments, into: @platform, on: "2026-03-05",
                                            boundaries: { "2026-03-09" => [ @pod, @squads ], "2026-03-20" => [ @squads, @pod ] })
      end

      moved = drift.changes.reject { %i[structure_withdrawn structure_declared].include?(it.change.kind) }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "fold the type changes a move holds across the withdrawal of the structure above the one it joined (#745)" do
      division, area = Array.new(2) { SecureRandom.uuid_v7 }
      on(Time.utc(2026, 2, 3, 9)) do
        @admin.create_unit(division, "Division", level_id: @squads, effective_on: "2026-01-01")
        @admin.move_unit(@platform, division, effective_on: "2026-02-02")
        @admin.declare_structure(division, levels: [ { level_id: area, name: "Area", parent_level_ids: [ area ], top: true } ],
                                           conversion: { @squads => area }, effective_on: "2026-02-03")
      end
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => area }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 20, 9)) { @admin.withdraw_structure(division, conversion: { area => @squads }, effective_on: "2026-03-20") }
      on(Time.utc(2026, 3, 21, 9)) do
        publish_move_held_across(@payments, into: @platform, on: "2026-03-05",
                                            boundaries: { "2026-03-09" => [ @pod, area ], "2026-03-20" => [ area, @squads ] })
      end

      moved = drift.changes.select { [ @payments, @cards ].include?(it.change.unit_id) }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "fold the type changes a move written through the command holds across a withdrawal, as its own conversions say (#745)" do
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @tribe }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }, withdrawn_conversion: { @squads => @squads })
      end

      moved = drift.changes.select { [ @payments, @cards ].include?(it.change.unit_id) }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "fold the type change a creation held across a withdrawal writes into the creation, and leave a plain creation alone (#745)" do
      add_hub
      fold, plain = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @tribe }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        @admin.create_unit(fold, "Fold", level_id: @pod, parent_id: @platform, effective_on: "2026-03-05", withdrawn_level_id: @squads)
        @admin.create_unit(plain, "Plain", level_id: @squads, parent_id: @platform, effective_on: "2026-03-10")
      end

      created = drift.changes.select { [ fold, plain ].include?(it.change.unit_id) }
      assert_equal [ [ :unit_created, fold, [ fold ] ], [ :unit_created, plain, nil ] ],
                   created.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids ] }.sort_by { it[1] == fold ? 0 : 1 }
    end

    should "leave a held creation's type change apart once the created unit has moved out of the plan (#745)" do
      fold = SecureRandom.uuid_v7
      scoped = SecureRandom.uuid_v7
      as_tenant { handler.create_plan(scoped, name: "Platform next year", base_on: BASE_ON, unit_ids: [ @platform ]) }
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @tribe }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        @admin.create_unit(fold, "Fold", level_id: @pod, parent_id: @platform, effective_on: "2026-03-05", withdrawn_level_id: @squads)
        @admin.move_unit(fold, @payments, effective_on: "2026-03-10")
      end

      report = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(scoped), today: Date.new(2026, 4, 1)).call }
      retyped = report.changes.find { it.change.kind == :unit_kind_changed && it.change.unit_id == fold }
      assert retyped, "the held creation's type change is in the report"
      assert_nil retyped.group
    end

    should "leave a type change written with such a move as its own when it changes a unit the move didn't carry (#745)" do
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @tribe }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        event_store.with_metadata(correlation_id: "one-request") do
          @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }, withdrawn_conversion: { @squads => @squads })
          @admin.change_unit_kind(@tab, @tribe, effective_on: "2026-03-09")
        end
      end

      moved = drift.changes.select { [ @payments, @cards, @tab ].include?(it.change.unit_id) }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ], [ :unit_kind_changed, @tab, nil ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "leave a second type change of a carried unit on a boundary day, written with the move, as its own (#745)" do
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @tribe }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        event_store.with_metadata(correlation_id: "one-request") do
          @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }, withdrawn_conversion: { @squads => @squads })
          @admin.change_unit_kind(@cards, @tribe, effective_on: "2026-03-09")
        end
      end

      moved = drift.changes.select { [ @payments, @cards ].include?(it.change.unit_id) }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ], [ :unit_kind_changed, @cards, nil ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "leave a type change written with a held move as its own when it changes a unit the move didn't carry, as the boundary would (#745)" do
      hub = add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @squads }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        publish_move_held_across(@payments, into: @platform, on: "2026-03-05", boundaries: { "2026-03-09" => [ @pod, @squads ] },
                                            apart: [ [ hub, @pod, @squads, "2026-03-09" ] ])
      end

      moved = drift.changes.select { [ @payments, @cards, hub ].include?(it.change.unit_id) }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ], [ :unit_kind_changed, hub, nil ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "leave a later type change that names no move as its own, though a boundary that day would explain it (#745)" do
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @squads }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        publish_move_held_across(@payments, into: @platform, on: "2026-03-05", boundaries: {}, carried: [ @payments ],
                                            apart: [ [ @payments, @pod, @squads, "2026-03-09" ] ])
      end

      kinds = drift.changes.select { [ @payments, @cards ].include?(it.change.unit_id) }.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids ] }
      assert_equal [ [ :moved_between_structures, @payments, [ @payments ] ], [ :unit_kind_changed, @payments, nil ] ], kinds
    end

    should "keep a carried unit's type changes with the move after a later move takes the unit out that day (#745)" do
      add_hub
      on(Time.utc(2026, 3, 9, 9)) { @admin.withdraw_structure(@platform, conversion: { @pod => @tribe }, effective_on: "2026-03-09") }
      on(Time.utc(2026, 3, 10, 9)) do
        @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }, withdrawn_conversion: { @squads => @squads })
      end
      on(Time.utc(2026, 3, 11, 9)) { @admin.move_unit(@cards, @ledger, effective_on: "2026-03-09") }

      moved = drift.changes.select { [ @payments, @cards ].include?(it.change.unit_id) && it.change.kind != :unit_moved }
      assert_equal [ [ :moved_between_structures, @payments, [ @cards, @payments ].sort ] ],
                   moved.map { [ it.change.kind, it.change.unit_id, it.group&.unit_ids&.sort ] }
    end

    should "say only that it crossed when the move was written before it named the structures" do
      on(Time.utc(2026, 3, 5, 9)) { @admin.move_unit(@payments, @platform, effective_on: "2026-03-05", conversion: { @squads => @pod }) }
      query = as_tenant { TeamPlanning::Drift.new(context: context_for(@planner), plan: TeamPlanningPlan.find(@plan_id), today: Date.new(2026, 4, 1)) }
      query.define_singleton_method(:events_by_id) do |ids|
        super(ids).transform_values do |event|
          next event unless event.is_a?(OrgGraph::Events::UnitMoved)

          event.class.new(event_id: event.event_id, data: event.data.except(:structure_left_id, :structure_joined_id), metadata: event.metadata.to_h)
        end
      end

      moved = as_tenant { query.call }.changes.sole
      assert_equal [ :moved_between_structures, nil, nil, [ @cards, @payments ].sort ], [ moved.change.kind, moved.change.before, moved.change.after, moved.group.unit_ids.sort ]
    end
  end

  should "have no drift while the base is still to come" do
    on(Time.utc(2026, 2, 20, 9)) { @org.change_title(@ada.id, "Senior Engineer", **ESPALIA, effective_on: "2026-02-20") }

    assert_empty drift(today: Date.new(2026, 2, 20)).changes
    assert_empty drift(today: Date.new(2026, 3, 1)).changes
  end

  should "name the people a change names, and a forgotten person a former member" do
    on(Time.utc(2026, 3, 10, 9)) { @org.change_manager(@ada.id, @brook.id, **ESPALIA, effective_on: "2026-03-10") }

    report = drift
    assert_equal [ "Ada Quill", "Brook Tamsin" ], [ report.name_of(@ada.id), report.name_of(@brook.id) ]

    as_tenant { @brook.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }
    assert_equal Person::FORMER_MEMBER, drift.name_of(@brook.id)
  end

  should "let a viewer read the drift, and refuse anyone outside the plan, a tenant admin included" do
    viewer, outsider = as_tenant do
      Array.new(2) { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    end
    as_tenant { handler.add_member(@plan_id, viewer.person.id, role: "viewer") }

    assert_empty drift(as: viewer).changes
    assert_raises(Pundit::NotAuthorizedError) { drift(as: outsider) }
  end

  should "refuse another tenant's admin" do
    other = create(:tenant)
    stranger = ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, role: :admin, person: create(:person, tenant: other)) }

    assert_raises(Pundit::NotAuthorizedError) { drift(as: stranger) }
  end
end
