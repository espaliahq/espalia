# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class OrgGraph::MoveIntoStructureTest < ActiveSupport::TestCase
  include RebuildLock

  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @admin = OrgGraph::StructureCommandHandler.new(actor: admin_context)
    @today = Date.new(2026, 11, 1)
    travel_to Time.zone.parse("2026-11-10 09:00")
    @tribe, @squad, @pod, @region, @group, @stream = Array.new(6) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.define_taxonomy([ { level_id: @region, name: "Region" }, { level_id: @tribe, name: "Tribe" }, { level_id: @squad, name: "Squad" },
                                { level_id: @pod, name: "Pod" } ],
                              effective_on: @today)
    end
    @payments = create_unit("Payments", @tribe)
    @core = create_unit("Core", @tribe)
    @ledger = create_unit("Ledger", @squad, parent_id: @core)
    @till = create_unit("Till", @pod, parent_id: @ledger)
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: {}, effective_on: @today + 1) }
  end

  should "move a team into a unit's own structure, converting it and the units beneath it in one change" do
    as_tenant do
      @ada = create(:person, tenant: @tenant)
      @people = OrgGraph::CommandHandler.new(actor: SYSTEM)
      @people.record_person(@ada.id, provider: "espalia", effective_on: @today.iso8601, employment_status: "employed")
      @people.set_membership(@ada.id, @till, provider: "espalia", effective_on: @today.iso8601, allocation: 1.0)
      @system.add_unit_owner(@ledger, @ada.id, effective_on: @today)
    end
    history = as_tenant { [ @ledger, @till ].to_h { [ it, OrgUnitActivity.for_unit(it).pluck(:event_id) ] } }

    Rails.configuration.event_store.with_metadata(correlation_id: "request-1") { move_in }

    assert_equal [ @payments, @payments ], [ @ledger, @till ].map { structure.structure_in_force(it) }
    assert_equal [ @group, @stream ], [ @ledger, @till ].map { structure.unit(it).level_id }
    assert_equal [ @payments, @ledger ], [ @ledger, @till ].map { structure.unit(it).parent_id }
    assert_empty structure.misplaced_units

    moved = event_store.read.of_type(OrgGraph::Events::UnitMoved).backward.first
    assert_equal({ @squad => @group, @pod => @stream }, moved.data[:conversion])
    kinds = event_store.read.of_type(OrgGraph::Events::UnitKindChanged).to_a
    assert_equal [ "request-1" ] * 3, [ moved, *kinds ].map { it.metadata[:correlation_id] }

    as_tenant do
      assert_equal [ @ada.id ], OrgUnit.find(@ledger).owners.map(&:id)
      assert_equal [ @ada.id ], OrgMembership.where(unit_id: @till).pluck(:person_id)
      history.each { |unit, ids| assert_equal ids, OrgUnitActivity.for_unit(unit).pluck(:event_id).last(ids.size) }
    end
  end

  should "name a nested structure's first declaration when the one above stood withdrawn before it" do
    x, y = Array.new(2) { SecureRandom.uuid_v7 }
    hub = create_unit("Hub", @group, parent_id: @payments, on: @today + 1)
    as_tenant do
      @admin.withdraw_structure(@payments, conversion: { @group => @squad, @stream => @pod }, effective_on: @today + 2)
      @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group, @pod => @stream }, effective_on: @today + 4)
      @admin.declare_structure(hub, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true },
                                              { level_id: y, name: "Y", parent_level_ids: [ x ], top: false } ],
                                    conversion: {}, effective_on: @today + 6)
    end

    error = assert_raises(RuntimeError) { create_unit("Crew", x, parent_id: hub, on: @today + 3) }
    assert_equal "Hub's structure begins on #{@today + 6}, so date the change then or later", error.message

    create_unit("Crew", x, parent_id: hub, on: @today + 6)
  end

  should "refuse a change beneath a structure withdrawn today, dated a day it stood declared, and a conversion across rules above that changed" do
    as_tenant do
      move_in(on: @today + 1)
      @admin.withdraw_structure(@payments, conversion: { @group => @squad, @stream => @pod }, effective_on: @today + 3)
      @system.add_level(SecureRandom.uuid_v7, "Extra", parent_ids: [], top: true, effective_on: @today + 5)
    end
    pocket = create_unit("Pocket", @squad, parent_id: @core)
    nook = create_unit("Nook", @pod, parent_id: pocket)

    refused = "Payments's structure was withdrawn on #{@today + 3}, so date the change then or later"
    assert_equal refused, assert_raises(RuntimeError) { create_unit("Crew", @pod, parent_id: @ledger, on: @today + 2) }.message
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { @admin.move_unit(nook, @ledger, effective_on: @today + 2) } }.message
    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(nook, @ledger, effective_on: @today + 2, conversion: {}, withdrawn_conversion: {}) } }
    assert_equal "The rules above Payments's structure changed on #{@today + 5}, so date the move then or later", error.message
  end

  should "count a conversion entry by the type each unit holds today, as a move can't predate a change to one" do
    lane = SecureRandom.uuid_v7
    as_tenant do
      @system.add_level(lane, "Lane", parent_ids: [ @squad ], top: false, effective_on: @today)
      @admin.change_unit_kind(@till, lane, effective_on: @today + 4)
    end

    [ { @squad => @group, @pod => @stream }, { @squad => @group, lane => @stream } ].each do |conversion|
      error = assert_raises(RuntimeError) { move_in(conversion:, on: @today + 2) }
      assert_equal "Till changed on #{@today + 4}, so date the move then or later", error.message
    end
    error = assert_raises(RuntimeError) { move_in(conversion: { @squad => @group, @pod => @stream }, on: @today + 4) }
    assert_equal "Say what Lane units become", error.message

    move_in(conversion: { @squad => @group, lane => @stream }, on: @today + 4)
    assert_equal @stream, structure.unit(@till).level_id
  end

  should "accept a placement and a move dated back beneath a structure never withdrawn" do
    pocket = create_unit("Pocket", @squad, parent_id: @core)
    crew = create_unit("Crew", @group, parent_id: @payments, on: @today + 1)
    as_tenant { @admin.move_unit(pocket, crew, effective_on: @today + 2, conversion: { @squad => @stream }) }

    assert_equal [ crew, @stream ], [ structure.unit(pocket).parent_id, structure.unit(pocket).level_id ]
    assert_equal @payments, structure.structure_in_force(pocket)
  end

  context "a change dated a day a structure since withdrawn stood declared" do
    setup do
      @pocket = create_unit("Pocket", @squad, parent_id: @core)
      as_tenant { @admin.withdraw_structure(@payments, conversion: {}, effective_on: @today + 3) }
      @refused = "Payments's structure was withdrawn on #{@today + 3}, so date the change then or later"
    end

    should "refuse a placement, naming the day it was withdrawn" do
      assert_equal @refused, assert_raises(RuntimeError) { create_unit("Crew", @squad, parent_id: @payments, on: @today + 2) }.message
      assert_equal @refused, assert_raises(RuntimeError) { create_unit("Crew", @squad, parent_id: @payments, on: @today) }.message

      create_unit("Crew", @squad, parent_id: @payments, on: @today + 3)
    end

    should "refuse a move with no conversion, ask one with a conversion what its units become while the structure stood declared, and date one a later move ends after it" do
      assert_equal @refused, assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@pocket, @payments, effective_on: @today + 2) } }.message
      asked = "Say what Squad units become while Payments's structure stood declared, from #{@today + 2}"
      assert_equal asked, assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@pocket, @payments, effective_on: @today + 2, conversion: {}, withdrawn_conversion: {}) } }.message

      as_tenant do
        @admin.move_unit(@pocket, @payments, effective_on: @today + 4)
        @admin.move_unit(@pocket, @core, effective_on: @today + 5)
      end
      error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@pocket, @payments, effective_on: @today + 2, conversion: {}, withdrawn_conversion: {}) } }
      assert_equal "Pocket changed on #{@today + 5}, so date the move then or later", error.message
    end

    should "refuse changing a move back to a day it stood declared, naming the day it was withdrawn" do
      as_tenant do
        @admin.move_unit(@pocket, @payments, effective_on: @today + 4)
        @admin.move_unit(@pocket, @core, effective_on: @today + 5)
      end
      cause = as_tenant { OrgUnitActivity.where(unit_id: @pocket, event_type: "UnitMoved").order(:position).last.cause_id }

      error = assert_raises(RuntimeError) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).change_back_group(cause, effective_on: @today + 2) }
      end
      assert_equal @refused, error.message
    end

    should "refuse a move out of another structure with no withdrawn conversion, naming the day, and ask one with it what its units become" do
      x, y = Array.new(2) { SecureRandom.uuid_v7 }
      as_tenant do
        @admin.declare_structure(@core, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true },
                                                  { level_id: y, name: "Y", parent_level_ids: [ x ], top: false } ],
                                        conversion: { @squad => x, @pod => y }, effective_on: @today)
      end

      assert_equal @refused, assert_raises(RuntimeError) { move_in(conversion: { x => @group, y => @stream }, on: @today + 2) }.message
      error = assert_raises(RuntimeError) { move_in(conversion: { x => @group, y => @stream }, on: @today + 2, withdrawn_conversion: {}) }
      assert_equal "Say what X and Y units become while Payments's structure stood withdrawn, from #{@today + 3}", error.message

      move_in(conversion: { x => @group, y => @stream }, on: @today + 2, withdrawn_conversion: { x => @squad, y => @pod })
      assert_equal [ @squad, @pod ], [ @ledger, @till ].map { structure.unit(it).level_id }
    end
  end

  should "name the day a parent left a structure, not its later withdrawal, when a change predates the move out" do
    pocket = create_unit("Pocket", @squad, parent_id: @core)
    as_tenant do
      move_in(unit: pocket, conversion: { @squad => @group }, on: @today + 2)
      @admin.move_unit(pocket, @core, effective_on: @today + 4, conversion: { @group => @squad })
      @admin.withdraw_structure(@payments, conversion: {}, effective_on: @today + 6)
    end

    error = assert_raises(RuntimeError) { create_unit("Crew", @pod, parent_id: pocket, on: @today + 3) }
    assert_equal "Pocket joined the organisation's structure on #{@today + 4}, so date the change then or later", error.message
  end

  context "a change beneath a structure declared inside one since withdrawn" do
    setup do
      @x, @y = Array.new(2) { SecureRandom.uuid_v7 }
      @hub = create_unit("Hub", @group, parent_id: @payments, on: @today + 1)
      @den = create_unit("Den", @stream, parent_id: @hub, on: @today + 1)
      @lair = create_unit("Lair", @stream, parent_id: @hub, on: @today + 1)
      as_tenant do
        @admin.declare_structure(@hub, levels: [ { level_id: @x, name: "X", parent_level_ids: [], top: true },
                                                 { level_id: @y, name: "Y", parent_level_ids: [ @x, @y ], top: true } ],
                                       conversion: { @stream => @y }, effective_on: @today + 2)
        @admin.withdraw_structure(@payments, conversion: { @group => @squad }, effective_on: @today + 3)
      end
      @before_inner = "Hub's structure begins on #{@today + 2}, so date the change then or later"
    end

    should "accept a placement dated a day the inner structure governed, while it still stands" do
      crew = create_unit("Crew", @x, parent_id: @hub, on: @today + 2)

      assert_equal [ @hub, @x ], [ structure.unit(crew).parent_id, structure.unit(crew).level_id ]
    end

    should "accept a move dated back beneath the inner structure, while it still stands" do
      pocket = create_unit("Pocket", @squad, parent_id: @core)
      move_in(unit: pocket, parent_id: @hub, conversion: { @squad => @x }, on: @today + 2)

      assert_equal [ @hub, @x ], [ structure.unit(pocket).parent_id, structure.unit(pocket).level_id ]
    end

    should "accept a placement dated back beneath a unit inside the inner structure" do
      nook = create_unit("Nook", @x, parent_id: @hub, on: @today + 2)
      crew = create_unit("Crew", @y, parent_id: nook, on: @today + 2)

      assert_equal [ nook, @y ], [ structure.unit(crew).parent_id, structure.unit(crew).level_id ]
    end

    should "name the inner structure's first declaration for a placement dated before it" do
      assert_equal @before_inner, assert_raises(RuntimeError) { create_unit("Crew", @x, parent_id: @hub, on: @today + 1) }.message
      assert_equal @before_inner, assert_raises(RuntimeError) { create_unit("Crew", @y, parent_id: @den, on: @today + 1) }.message
    end

    should "name the inner structure's first declaration for a move dated before it" do
      pocket = create_unit("Pocket", @squad, parent_id: @core)

      assert_equal @before_inner, assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@den, @lair, effective_on: @today + 1) } }.message
      assert_equal @before_inner, assert_raises(RuntimeError) { move_in(unit: pocket, parent_id: @hub, conversion: { @squad => @y }) }.message
      assert_equal @before_inner, assert_raises(RuntimeError) { move_in(unit: @den, parent_id: @core, conversion: { @y => @squad }) }.message
    end

    should "name the day the inner structure was declared again when its first day is refused too" do
      as_tenant do
        @admin.withdraw_structure(@hub, conversion: { @y => @pod }, effective_on: @today + 4)
        @admin.declare_structure(@hub, levels: [ { level_id: @x, name: "X", parent_level_ids: [], top: true },
                                                 { level_id: @y, name: "Y", parent_level_ids: [ @x, @y ], top: true } ],
                                       conversion: { @pod => @y }, effective_on: @today + 5)
      end

      error = assert_raises(RuntimeError) { create_unit("Crew", @x, parent_id: @hub, on: @today + 1) }
      assert_equal "Hub's structure stood withdrawn on #{@today + 4}, so date the change #{@today + 5} or later", error.message
    end

    should "name the inner structure's withdrawal when it governed the day of the change" do
      as_tenant { @admin.withdraw_structure(@hub, conversion: { @y => @pod }, effective_on: @today + 5) }

      error = assert_raises(RuntimeError) { create_unit("Crew", @pod, parent_id: @hub, on: @today + 2) }
      assert_equal "Hub's structure was withdrawn on #{@today + 5}, so date the change then or later", error.message
    end

    should "name the latest withdrawal when the change spans days each structure governed" do
      as_tenant { @admin.withdraw_structure(@hub, conversion: { @y => @pod }, effective_on: @today + 5) }

      error = assert_raises(RuntimeError) { create_unit("Crew", @pod, parent_id: @hub, on: @today + 1) }
      assert_equal "Hub's structure was withdrawn on #{@today + 5}, so date the change then or later", error.message
    end
  end

  should "refuse a change beneath a nested structure dated before its first declaration, naming that day" do
    x, y = Array.new(2) { SecureRandom.uuid_v7 }
    pocket = create_unit("Pocket", @squad, parent_id: @core)
    as_tenant do
      @admin.declare_structure(@core, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true },
                                                { level_id: y, name: "Y", parent_level_ids: [ x ], top: false } ],
                                      conversion: { @squad => x, @pod => y }, effective_on: @today + 5)
      @admin.move_unit(@core, @payments, effective_on: @today + 8, conversion: { @tribe => @group })
    end

    refused = "Core's structure begins on #{@today + 5}, so date the change then or later"
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, pocket, effective_on: @today + 3) } }.message
    assert_equal refused, assert_raises(RuntimeError) { create_unit("Crew", y, parent_id: @ledger, on: @today + 3) }.message
  end

  context "a change dated while a nested structure stands withdrawn" do
    setup do
      @pocket = create_unit("Pocket", @squad, parent_id: @core)
      @nook = create_unit("Nook", @squad, parent_id: @core)
      x, y, x2, y2 = Array.new(4) { SecureRandom.uuid_v7 }
      as_tenant do
        @admin.declare_structure(@core, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true },
                                                  { level_id: y, name: "Y", parent_level_ids: [ x ], top: false } ],
                                        conversion: { @squad => x, @pod => y }, effective_on: @today + 2)
        @admin.withdraw_structure(@core, conversion: { x => @squad, y => @pod }, effective_on: @today + 3)
        @admin.declare_structure(@core, levels: [ { level_id: x2, name: "X2", parent_level_ids: [], top: true },
                                                  { level_id: y2, name: "Y2", parent_level_ids: [ x2 ], top: false } ],
                                        conversion: { @squad => x2, @pod => y2 }, effective_on: @today + 5)
      end
    end

    should "rebuild, and answer the reads and the taxonomy check, across the withdrawal" do
      projections = [ OrgGraph::Projections::Structure, OrgGraph::Projections::History, OrgGraph::Projections::UnitActivity ]
      projections.each do |projection|
        as_tenant { projection.reset!(tenant: @tenant) }
        Projections::Replayer.replay(projection_class: projection, tenant: @tenant)
      end
      context = admin_context

      as_tenant do
        assert_equal [ 3, [], [] ], OrgGraph::TaxonomyCheck.new.then { [ it.structures, it.misplaced, it.out_of_order ] }
        (2..5).each do |offset|
          Operations::OrgGraph::AsOf.call(context:, params: { date: (@today + offset).iso8601, mode: "full" })
        end
        Operations::OrgGraph::ChangesBetween.call(context:, params: { from: @today.iso8601, to: (@today + 6).iso8601, mode: "full" })
        Operations::OrgGraph::UnitStructure.call(context:, params: { unit_id: @core })
      end
      assert_empty structure.misplaced_units
    end

    should "be refused, naming the day the structure was declared again" do
      error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 4) } }
      assert_equal "Core's structure stood withdrawn on #{@today + 4}, so date the change #{@today + 5} or later", error.message

      as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 5) }
      assert_equal @pocket, structure.unit(@till).parent_id
    end

    should "name the day it was declared again, though the declaring unit has since left and come back" do
      as_tenant do
        @admin.move_unit(@core, @payments, effective_on: @today + 6, conversion: { @tribe => @group })
        @admin.move_unit(@core, nil, effective_on: @today + 7, conversion: { @group => @tribe })
      end

      error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 4) } }
      assert_equal "Core's structure stood withdrawn on #{@today + 4}, so date the change #{@today + 5} or later", error.message

      as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 5) }
      assert_equal @pocket, structure.unit(@till).parent_id
    end

    should "name the day it was declared again, though the declaring unit has since moved into another structure" do
      as_tenant { @admin.move_unit(@core, @payments, effective_on: @today + 6, conversion: { @tribe => @group }) }

      error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 4) } }
      assert_equal "Core's structure stood withdrawn on #{@today + 4}, so date the change #{@today + 5} or later", error.message

      as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 5) }
      assert_equal @pocket, structure.unit(@till).parent_id
    end

    context "for a placement a later move ends" do
      should "be refused while the placement holds on a day the structure stood withdrawn" do
        as_tenant do
          @admin.move_unit(@till, @nook, effective_on: @today + 5)
          leave_and_come_back
        end

        error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 4) } }
        assert_equal "Core's structure stood withdrawn on #{@today + 4}, so date the change #{@today + 5} or later", error.message
      end

      should "name the day it was declared again, though the declaring unit sat in another structure during the placement" do
        as_tenant do
          @admin.move_unit(@till, @nook, effective_on: @today + 7)
          leave_and_come_back
        end

        error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 4) } }
        assert_equal "Core's structure stood withdrawn on #{@today + 4}, so date the change #{@today + 5} or later", error.message

        as_tenant { @admin.move_unit(@till, @pocket, effective_on: @today + 5) }
        assert_equal @nook, structure.unit(@till).parent_id
      end
    end
  end

  should "accept a move straight beneath a declaring unit dated on a day its structure stood withdrawn, typed by each day's rules" do
    quay = SecureRandom.uuid_v7
    as_tenant do
      @system.add_level(quay, "Quay", parent_ids: [], top: true, effective_on: @today)
      @admin.withdraw_structure(@payments, conversion: {}, effective_on: @today + 3)
      @system.remove_level(quay, effective_on: @today + 5)
      @admin.declare_structure(@payments, levels: [ { level_id: quay, name: "Quay", parent_level_ids: [], top: true }, *groups_and_streams ],
                                          conversion: {}, effective_on: @today + 5)
    end

    as_tenant { @admin.move_unit(@till, @payments, effective_on: @today + 4, conversion: { @pod => quay }, withdrawn_conversion: {}) }
    assert_equal [ @pod, quay ], [ @today + 4, @today + 5 ].map { structure.send(:kind_on, @till, it.iso8601) }
    assert_equal @payments, structure.unit(@till).parent_id
  end

  should "refuse changing back a move out to a day the structure stood withdrawn, naming the day it was declared again" do
    quay = SecureRandom.uuid_v7
    as_tenant do
      @system.add_level(quay, "Quay", parent_ids: [], top: true, effective_on: @today)
      @admin.withdraw_structure(@payments, conversion: {}, effective_on: @today + 2)
      @system.remove_level(quay, effective_on: @today + 3)
      @admin.declare_structure(@payments, levels: [ { level_id: quay, name: "Quay", parent_level_ids: [], top: true }, *groups_and_streams ],
                                          conversion: {}, effective_on: @today + 3)
    end
    pier = create_unit("Pier", quay, parent_id: @payments, on: @today + 3)
    as_tenant do
      @admin.move_unit(pier, nil, effective_on: @today + 4, conversion: { quay => @region })
      @admin.withdraw_structure(@payments, conversion: {}, effective_on: @today + 5)
      @system.add_level(quay, "Quay", parent_ids: [], top: true, effective_on: @today + 5)
      @system.remove_level(quay, effective_on: @today + 7)
      @admin.declare_structure(@payments, levels: [ { level_id: quay, name: "Quay", parent_level_ids: [], top: true }, *groups_and_streams ],
                                          conversion: {}, effective_on: @today + 7)
    end
    cause = as_tenant { OrgUnitActivity.where(unit_id: pier, event_type: "UnitMoved").order(:position).last.cause_id }

    error = assert_raises(RuntimeError) do
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).change_back_group(cause, effective_on: @today + 6) }
    end
    assert_equal "Payments's structure stood withdrawn on #{@today + 6}, so date the change #{@today + 7} or later", error.message
  end

  should "judge a back-dated move only by the conversion entries its units use" do
    lane = SecureRandom.uuid_v7
    as_tenant { @admin.add_level(lane, "Lane", parent_ids: [], top: true, effective_on: @today + 5, structure_unit_id: @payments) }

    error = assert_raises(RuntimeError) { move_in(unit: @till, conversion: { @pod => lane }, on: @today + 3) }
    assert_equal "Lane begins on #{@today + 5}, so date this then or later", error.message

    error = assert_raises(ArgumentError) do
      move_in(conversion: { @squad => @group, @pod => @stream, @region => @group, @region.upcase => @stream }, on: @today + 3)
    end
    assert_equal "The conversion says two things Region units become", error.message

    move_in(conversion: { @squad => @group, @pod => @stream, @region => lane }, on: @today + 3)
    moved = event_store.read.of_type(OrgGraph::Events::UnitMoved).backward.first
    assert_equal({ @squad => @group, @pod => @stream }, moved.data[:conversion])
  end

  should "accept a move into a structure retyped while withdrawn, and refuse one from a day it had other rules" do
    quay = SecureRandom.uuid_v7
    as_tenant do
      @system.add_level(quay, "Quay", parent_ids: [ @tribe ], top: false, effective_on: @today)
      @admin.withdraw_structure(@payments, conversion: {}, effective_on: @today + 3)
      @admin.change_unit_kind(@payments, @region, effective_on: @today + 4)
      @system.remove_level(quay, effective_on: @today + 6)
      @admin.declare_structure(@payments, levels: [ { level_id: quay, name: "Quay", parent_level_ids: [], top: true }, *groups_and_streams ],
                                          conversion: {}, effective_on: @today + 6)
    end

    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, @payments, effective_on: @today + 2, conversion: { @pod => quay }, withdrawn_conversion: {}) } }
    assert_equal "Payments's structure had other rules from #{@today + 6}, so date the move then or later", error.message

    as_tenant { @admin.move_unit(@till, @payments, effective_on: @today + 3, conversion: { @pod => quay }, withdrawn_conversion: {}) }
    assert_equal [ @payments, quay ], [ structure.unit(@till).parent_id, structure.unit(@till).level_id ]
    assert_equal @pod, structure.send(:kind_on, @till, (@today + 3).iso8601)
  end

  should "accept a back-dated placement that a later move ends before its structure was withdrawn" do
    pocket = create_unit("Pocket", @squad, parent_id: @core)
    nook = create_unit("Nook", @squad, parent_id: @core)
    x, y, x2, y2 = Array.new(4) { SecureRandom.uuid_v7 }
    as_tenant do
      @admin.declare_structure(@core, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true },
                                                { level_id: y, name: "Y", parent_level_ids: [ x ], top: false } ],
                                      conversion: { @squad => x, @pod => y }, effective_on: @today + 2)
      @admin.move_unit(@till, nook, effective_on: @today + 3)
      @admin.withdraw_structure(@core, conversion: { x => @squad, y => @pod }, effective_on: @today + 5)
      @admin.declare_structure(@core, levels: [ { level_id: x2, name: "X2", parent_level_ids: [], top: true },
                                                { level_id: y2, name: "Y2", parent_level_ids: [ x2 ], top: false } ],
                                      conversion: { @squad => x2, @pod => y2 }, effective_on: @today + 6)
      @admin.move_unit(@till, pocket, effective_on: @today + 2)
    end

    moved = event_store.read.of_type(OrgGraph::Events::UnitMoved).backward.first
    assert_equal [ @till, pocket, (@today + 2).iso8601 ], moved.data.values_at(:unit_id, :parent_id, :effective_on)
    assert_equal nook, structure.unit(@till).parent_id
  end

  should "refuse a move straight beneath a declaring unit dated before its first declaration, naming that day" do
    x, y = Array.new(2) { SecureRandom.uuid_v7 }
    lone = create_unit("Lone", @squad)
    as_tenant do
      @admin.declare_structure(@core, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true },
                                                { level_id: y, name: "Y", parent_level_ids: [ x ], top: false } ],
                                      conversion: { @squad => x, @pod => y }, effective_on: @today + 3)
      @admin.move_unit(@core, @payments, effective_on: @today + 6, conversion: { @tribe => @group })
    end

    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(lone, @core, effective_on: @today + 2, conversion: { @squad => x }) } }
    assert_equal "Core's structure begins on #{@today + 3}, so date the change then or later", error.message
  end

  should "date a move no earlier than the day an HRIS handed its units back" do
    as_tenant do
      matches = { @region => {}, @tribe => { @payments => "t-1", @core => "t-2" }, @squad => { @ledger => "s-1" }, @pod => { @till => "p-1" } }
      matches.each { |level, units| @admin.hand_over_level(level, "hibob", field: "work.#{level}", matches: units, effective_on: @today + 2) }
      matches.keys.reverse_each { @admin.hand_back_level(it, effective_on: @today + 4) }
    end

    error = assert_raises(RuntimeError) { move_in(on: @today + 3) }
    assert_equal "Till changed on #{@today + 4}, so date the move then or later", error.message

    move_in(on: @today + 4)
    assert_equal @stream, structure.unit(@till).level_id
  end

  should "refuse a conversion on a move that crosses no structure" do
    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@ledger, @core, effective_on: @today, conversion: {}) } }
    assert_equal "Ledger stays in the organisation's structure, so the move takes no conversion", error.message

    lending = create_unit("Lending", @squad, parent_id: @core)
    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(lending, @ledger, effective_on: @today, conversion: {}) } }
    assert_equal "Lending stays in the organisation's structure, so the move takes no conversion", error.message
  end

  should "carry a unit with a structure of its own along, converting it and leaving its own units alone" do
    lane = SecureRandom.uuid_v7
    as_tenant do
      @admin.declare_structure(@ledger, levels: [ { level_id: lane, name: "Lane", parent_level_ids: [], top: true } ],
                                        conversion: { @pod => lane }, effective_on: @today + 1)
    end
    lending = create_unit("Lending", @squad, parent_id: @core, on: @today + 1)

    move_in(unit: @core, conversion: { @tribe => @group, @squad => @stream }, on: @today + 1)

    assert_equal [ @group, @stream, @stream, lane ], [ @core, @ledger, lending, @till ].map { structure.unit(it).level_id }
    assert_equal [ @payments, @payments, @payments, @ledger ], [ @core, @ledger, lending, @till ].map { structure.structure_in_force(it) }
    assert_equal [ lane ], structure.declared_structures.fetch(@ledger).kinds.map(&:id)
    assert_empty structure.misplaced_units
  end

  should "move a unit with a structure of its own on its own, converting only its type" do
    lane = SecureRandom.uuid_v7
    as_tenant do
      @admin.declare_structure(@ledger, levels: [ { level_id: lane, name: "Lane", parent_level_ids: [], top: true } ],
                                        conversion: { @pod => lane }, effective_on: @today + 1)
    end

    move_in(conversion: { @squad => @group }, on: @today + 1)

    assert_equal [ @group, lane ], [ @ledger, @till ].map { structure.unit(it).level_id }
    assert_equal [ @payments, @ledger ], [ @ledger, @till ].map { structure.structure_in_force(it) }
    moved = event_store.read.of_type(OrgGraph::Events::UnitMoved).backward.first
    assert_equal({ @squad => @group }, moved.data[:conversion])
  end

  should "refuse a unit that wouldn't fit, or a held type the conversion leaves out" do
    error = assert_raises(RuntimeError) { move_in(conversion: { @squad => @stream, @pod => @stream }) }
    assert_equal "These units wouldn't fit Payments's structure on #{@today + 1}: Ledger (Stream at the top), Till (Stream under Stream)", error.message

    error = assert_raises(RuntimeError) { move_in(conversion: { @squad => @group }) }
    assert_equal "Say what Pod units become", error.message
    assert_nil structure.structure_in_force(@ledger)
  end

  should "refuse two spellings of one type that map to different types" do
    error = assert_raises(ArgumentError) { move_in(conversion: { @squad.upcase => @group, @squad => @stream, @pod => @stream }) }
    assert_equal "The conversion says two things Squad units become", error.message
    assert_nil structure.structure_in_force(@ledger)
  end

  should "fit a moved unit to the type its new parent holds, whatever the conversion maps that type to" do
    cards = create_unit("Cards", @group, parent_id: @payments, on: @today + 1)
    wallet = create_unit("Wallet", @stream, parent_id: cards, on: @today + 1)
    lending = create_unit("Lending", @squad, parent_id: @core)

    error = assert_raises(RuntimeError) { move_in(unit: lending, parent_id: wallet, conversion: { @squad => @stream, @stream => @group }) }
    assert_equal "These units wouldn't fit Payments's structure on #{@today + 1}: Lending (Stream under Stream)", error.message

    move_in(unit: lending, parent_id: cards, conversion: { @squad => @stream, @stream => @group })
    assert_equal [ cards, @stream ], [ structure.unit(lending).parent_id, structure.unit(lending).level_id ]
  end

  should "date the move no earlier than the types it converts into or a change beneath, and no later than today" do
    error = assert_raises(RuntimeError) { move_in(on: @today) }
    assert_equal "Payments's structure begins on #{(@today + 1).iso8601}, so date the change then or later", error.message

    create_unit("Basket", @pod, parent_id: @ledger, on: @today + 3)
    error = assert_raises(RuntimeError) { move_in(on: @today + 2) }
    assert_equal "Basket changed on #{(@today + 3).iso8601}, so date the move then or later", error.message

    error = assert_raises(RuntimeError) { move_in(on: Date.new(2026, 11, 11)) }
    assert_equal "A move into another structure can't be dated after today", error.message

    move_in(on: @today + 3)
    assert_equal @payments, structure.structure_in_force(@ledger)
  end

  should "allow a move dated the day the structure last changed" do
    move_in(on: @today + 1)
    assert_equal @group, structure.unit(@ledger).level_id
  end

  should "refuse a change beneath a moved unit dated before it arrived" do
    move_in(on: @today + 3)

    error = assert_raises(RuntimeError) { create_unit("Basket", @stream, parent_id: @ledger, on: @today + 2) }
    assert_equal "Ledger joined Payments's structure on #{(@today + 3).iso8601}, so date the change then or later", error.message
    basket = create_unit("Basket", @stream, parent_id: @ledger, on: @today + 3)
    assert_equal @payments, structure.structure_in_force(basket)
  end

  should "refuse a unit from an HRIS" do
    hris = SecureRandom.uuid_v7
    as_tenant do
      @system.set_level_provider(@region, "hibob", field: "work.region", effective_on: @today)
      @system.create_unit(hris, "Imported", level_id: @region, effective_on: @today, provider: "hibob", external_ref: "r-1")
    end
    error = assert_raises(RuntimeError) { move_in(unit: hris, conversion: { @region => @group }) }
    assert_equal "HiBob supplies Imported; change it there", error.message

    error = assert_raises(RuntimeError) do
      as_tenant { @admin.move_unit(hris, @payments, effective_on: @today + 1, provider: "hibob", conversion: { @region => @group }) }
    end
    assert_equal "HiBob supplies Imported, so it can't move into Payments's structure", error.message
    assert_equal @region, structure.unit(hris).level_id
  end

  should "refuse an owner of both units who may not change the structure, before any check of the move" do
    owner = as_tenant do
      person = create(:person, tenant: @tenant)
      OrgGraph::CommandHandler.new(actor: SYSTEM).record_person(person.id, provider: "espalia", effective_on: @today.iso8601,
                                                                           employment_status: "employed")
      [ @core, @payments ].each { @system.add_unit_owner(it, person.id, effective_on: @today) }
      tenant_user = create(:tenant_user, tenant: @tenant, role: :member, person:)
      OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: tenant_user.user, tenant_user:, person:))
    end

    error = assert_raises(OrgGraph::Authorization::Refused) do
      as_tenant { owner.move_unit(@ledger, @payments, effective_on: @today + 1, conversion: { @squad => @stream }) }
    end
    assert_equal "You need the right to change both structures to move a unit between them", error.message
    assert_nil structure.structure_in_force(@ledger)
    error = assert_raises(RuntimeError) { as_tenant { owner.move_unit(@ledger, @payments, effective_on: @today + 1) } }
    assert_equal "Moving Ledger out of the organisation's structure into Payments's structure changes its type, so say what each type it moves becomes", error.message

    error = assert_raises(OrgGraph::Authorization::Refused) { as_tenant { @system.move_unit(@ledger, @payments, effective_on: @today + 1, conversion: {}) } }
    assert_equal "The system cannot change a structure", error.message
  end

  should "refuse a move into a structure while the kinds are rebuilt, telling only a caller who may make it" do
    [ OrgGraph::Projections::History, OrgGraph::Projections::Structure ].each do |projection|
      while_rebuilding(@tenant, projection) do
        assert_raises(ProjectionVersion::Rebuilding) { move_in }
        assert_raises(OrgGraph::Authorization::Refused) do
          as_tenant { @system.move_unit(@ledger, @payments, effective_on: @today + 1, conversion: { @squad => @group, @pod => @stream }) }
        end
      end
    end
    assert_nil structure.structure_in_force(@ledger)
  end

  should "share one cause outside a request, and change back only as a whole" do
    move_in
    as_tenant do
      cause_id = OrgUnitActivity.find_by!(unit_id: @ledger, event_type: "UnitMoved").cause_id
      entries = OrgUnitActivity.where(cause_id:).to_a
      assert_equal [ [ @ledger, "UnitKindChanged" ], [ @ledger, "UnitMoved" ], [ @till, "UnitKindChanged" ] ].sort,
                   entries.map { [ it.unit_id, it.event_type ] }.sort
      change_back = OrgGraph::ChangeBackHandler.new(actor: SYSTEM)
      entries.each do |entry|
        error = assert_raises(RuntimeError) { OrgGraph::ChangeBackHandler.new(actor: admin_context).change_back(entry) }
        assert_equal OrgGraph::ChangeBackHandler::WHOLE_MOVE, error.message
      end
      assert_equal "The system cannot change a structure", change_back.group_refusal(cause_id)
      assert_nil OrgGraph::ChangeBackHandler.new(actor: admin_context).group_refusal(cause_id)
    end
  end

  context "removing a tenant-wide type" do
    should "allow it once every holder has retired, dated after the last retirement" do
      north = create_unit("North", @region)
      as_tenant { @admin.retire_unit(north, effective_on: @today + 2) }

      error = assert_raises(RuntimeError) { remove_level(@region, on: @today + 2) }
      assert_equal "North was a Region until #{(@today + 2).iso8601}, so date its removal after then", error.message

      remove_level(@region, on: @today + 3)
      assert_nil structure.taxonomy.kind(@region)
    end

    should "not count a retired unit left beneath a moved-in team as still holding its type" do
      basket = create_unit("Basket", @pod, parent_id: @ledger)
      as_tenant { @admin.retire_unit(basket, effective_on: @today + 1) }
      move_in(on: @today + 2)
      assert_equal @pod, structure.unit(basket).level_id

      error = assert_raises(RuntimeError) { remove_level(@pod, on: @today + 1) }
      assert_match(/ was a Pod until #{(@today + 1).iso8601}, so date its removal after then\z/, error.message)

      remove_level(@pod, on: @today + 2)
      assert_nil structure.taxonomy.kind(@pod)
    end

    should "refuse it while a live unit still holds it" do
      error = assert_raises(RuntimeError) { remove_level(@tribe, on: @today + 3) }
      assert_equal "Tribe can't be removed, as it holds Core and Payments", error.message
    end
  end

  should "replay a move written before moves took a conversion as it always read" do
    lending = create_unit("Lending", @tribe)
    as_tenant { @system.move_unit(@ledger, lending, effective_on: @today + 1) }
    moved = event_store.read.of_type(OrgGraph::Events::UnitMoved).backward.first
    assert_not moved.data.key?(:conversion)
    assert_nil structure.structure_in_force(@ledger)
    assert_equal @squad, structure.unit(@ledger).level_id
    as_tenant { assert_equal({ "parent_id" => moved.data[:parent_id] }, OrgUnitActivity.for_unit(@ledger).first.after) }
  end

  should "accept a back-dated move a later move ends before the new parent's structure begins" do
    den = back_dated_move_setup

    as_tenant { @admin.move_unit(den, @hub, effective_on: @today + 2) }

    moved = event_store.read.of_type(OrgGraph::Events::UnitMoved).to_a.select { it.data[:unit_id] == den }
    assert_equal [ [ @hub, (@today + 2).iso8601 ], [ @wing, (@today + 3).iso8601 ] ],
                 moved.map { [ it.data[:parent_id], it.data[:effective_on] ] }.sort_by(&:last)
    assert_nil moved.find { it.data[:parent_id] == @hub }.data[:conversion]
    assert_equal [ @stream, @wing, @payments ], [ structure.unit(den).level_id, structure.unit(den).parent_id, structure.structure_in_force(den) ]
    assert_empty structure.misplaced_units
  end

  should "refuse a conversion on a back-dated move that never sits in the new parent's structure" do
    den = back_dated_move_setup

    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(den, @hub, effective_on: @today + 2, conversion: { @stream => @y }) } }
    assert_equal "Den stays in Payments's structure, so the move takes no conversion", error.message
  end

  should "refuse a back-dated move that still holds on the day the new parent's structure begins" do
    den = back_dated_move_setup(ended_on: @today + 6)
    begins = "Hub's structure begins on #{@today + 5}, so date the change then or later"

    assert_equal begins, assert_raises(RuntimeError) { as_tenant { @admin.move_unit(den, @hub, effective_on: @today + 2, conversion: {}) } }.message
    fin = create_unit("Fin", @stream, parent_id: @annex, on: @today + 1)
    assert_equal begins, assert_raises(RuntimeError) { as_tenant { @admin.move_unit(fin, @hub, effective_on: @today + 2, conversion: {}) } }.message
  end

  should "accept a back-dated move a later move ends before two nested structures begin" do
    wing, x, y = Array.new(3) { SecureRandom.uuid_v7 }
    hall = create_unit("Hall", @tribe)
    room = create_unit("Room", @squad, parent_id: hall)
    nook = create_unit("Nook", @squad, parent_id: @core)
    pip = create_unit("Pip", @pod, parent_id: @ledger)
    as_tenant do
      @admin.move_unit(pip, nook, effective_on: @today + 2)
      @admin.declare_structure(hall, levels: [ { level_id: wing, name: "Wing", parent_level_ids: [], top: true } ],
                                     conversion: { @squad => wing }, effective_on: @today + 3)
      @admin.declare_structure(room, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true },
                                               { level_id: y, name: "Y", parent_level_ids: [ x ], top: false } ],
                                     conversion: {}, effective_on: @today + 4)
    end

    as_tenant { @admin.move_unit(pip, room, effective_on: @today + 1) }

    assert_equal [ @pod, nook, nil ], [ structure.unit(pip).level_id, structure.unit(pip).parent_id, structure.structure_in_force(pip) ]
    assert_empty structure.misplaced_units
  end

  should "refuse a back-dated conversion that would join the structure above the new parent's" do
    back_dated_move_setup
    nook = create_unit("Nook", @squad, parent_id: @core)
    as_tenant { @admin.move_unit(@till, nook, effective_on: @today + 3) }

    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@till, @hub, effective_on: @today + 2, conversion: { @pod => @stream }) } }
    assert_equal "Hub's structure begins on #{@today + 5}, so date the change then or later", error.message
  end

  should "refuse a back-dated move ended before the parent's structure begins once the unit sits in it today" do
    x = SecureRandom.uuid_v7
    hub = create_unit("Hub", @group, parent_id: @payments, on: @today + 1)
    annex = create_unit("Annex", @group, parent_id: @payments, on: @today + 1)
    den = create_unit("Den", @stream, parent_id: annex, on: @today + 1)
    as_tenant do
      @admin.move_unit(den, hub, effective_on: @today + 3)
      @admin.declare_structure(hub, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true } ],
                                    conversion: { @stream => x }, effective_on: @today + 5)
    end

    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(den, hub, effective_on: @today + 2) } }
    assert_equal "Hub's structure begins on #{@today + 5}, so date the change then or later", error.message
  end

  should "refuse a back-dated move beneath a unit below it as a loop, before weighing its conversion" do
    x = SecureRandom.uuid_v7
    acme = create_unit("Acme", @tribe)
    as_tenant do
      @admin.move_unit(@ledger, acme, effective_on: @today + 3)
      @admin.declare_structure(@till, levels: [ { level_id: x, name: "X", parent_level_ids: [], top: true } ],
                                      conversion: { @pod => x }, effective_on: @today + 5)
    end

    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@ledger, @till, effective_on: @today + 2, conversion: { @squad => x }) } }
    assert_equal "A unit can't move beneath itself or a unit below it", error.message
  end

  private

  # Den sits in Payments's structure and moves to Wing on ended_on; Hub
  # declares a structure of its own on +5.
  def back_dated_move_setup(ended_on: @today + 3)
    @x, @y = Array.new(2) { SecureRandom.uuid_v7 }
    @hub = create_unit("Hub", @group, parent_id: @payments, on: @today + 1)
    @annex = create_unit("Annex", @group, parent_id: @payments, on: @today + 1)
    @wing = create_unit("Wing", @group, parent_id: @payments, on: @today + 1)
    den = create_unit("Den", @stream, parent_id: @annex, on: @today + 1)
    as_tenant do
      @admin.move_unit(den, @wing, effective_on: ended_on)
      @admin.declare_structure(@hub, levels: [ { level_id: @x, name: "X", parent_level_ids: [], top: true },
                                               { level_id: @y, name: "Y", parent_level_ids: [ @x ], top: false } ],
                                     conversion: {}, effective_on: @today + 5)
    end
    den
  end

  def leave_and_come_back
    @admin.move_unit(@core, @payments, effective_on: @today + 6, conversion: { @tribe => @group })
    @admin.move_unit(@core, nil, effective_on: @today + 8, conversion: { @group => @tribe })
  end

  def move_in(unit: @ledger, parent_id: @payments, conversion: { @squad => @group, @pod => @stream }, on: @today + 1, **withdrawn)
    as_tenant { @admin.move_unit(unit, parent_id, effective_on: on, conversion:, **withdrawn) }
  end

  def remove_level(level_id, on:)
    as_tenant { @admin.remove_level(level_id, effective_on: on) }
  end

  def groups_and_streams
    [ { level_id: @group, name: "Group", parent_level_ids: [], top: true },
      { level_id: @stream, name: "Stream", parent_level_ids: [ @group ], top: false } ]
  end

  def admin_context
    as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
  end

  def event_store = Rails.configuration.event_store

  def structure = as_tenant { OrgGraph::Repository.new.load_structure }

  def create_unit(name, level_id, parent_id: nil, on: @today)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: on) }
    unit_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
