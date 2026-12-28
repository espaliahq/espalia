# frozen_string_literal: true

require "test_helper"

class OrgGraph::MoveHeldAcrossTest < ActiveSupport::TestCase
  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @admin = OrgGraph::StructureCommandHandler.new(actor: admin_context)
    @today = Date.new(2026, 11, 1)
    travel_to Time.zone.parse("2026-11-10 09:00")
    @tribe, @squad, @pod, @group, @stream, @band = Array.new(6) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.define_taxonomy([ { level_id: @tribe, name: "Tribe" }, { level_id: @squad, name: "Squad" }, { level_id: @pod, name: "Pod" } ],
                              effective_on: @today)
    end
    @payments = create_unit("Payments", @tribe)
    @core = create_unit("Core", @tribe)
    @ledger = create_unit("Ledger", @squad, parent_id: @core)
    @till = create_unit("Till", @pod, parent_id: @ledger)
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: {}, effective_on: @today + 1) }
    @hub = create_unit("Hub", @group, parent_id: @payments, on: @today + 1)
    as_tenant { @admin.withdraw_structure(@payments, conversion: { @group => @squad, @stream => @pod }, effective_on: @today + 3) }
  end

  should "type each unit by the rules of each day, beneath the unit it moved to" do
    move(conversion: { @squad => @group, @pod => @stream })

    assert_equal [ [ @core, @squad ], [ @ledger, @pod ] ], stood(@today + 1)
    assert_equal [ [ @payments, @group ], [ @ledger, @stream ] ], stood(@today + 2)
    assert_equal [ [ @payments, @squad ], [ @ledger, @pod ] ], stood(@today + 3)
    assert_equal [ nil, nil ], [ @ledger, @till ].map { structure.structure_in_force(it) }
    assert_empty structure.misplaced_units
  end

  should "write the move, then each unit's type on each side, in order" do
    move(conversion: { @squad => @group, @pod => @stream })

    written = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).backward.limit(5).to_a.reverse
    moved = written.first
    assert_equal [ @ledger, @payments, @core, (@today + 2).iso8601, nil, @payments ],
                 moved.data.values_at(:unit_id, :parent_id, :previous_parent_id, :effective_on, :structure_left_id, :structure_joined_id)
    assert_equal({ @squad => @group, @pod => @stream }, moved.data[:conversion].transform_keys(&:to_s))
    assert_equal [ [ @ledger, @squad, @group, @today + 2 ], [ @till, @pod, @stream, @today + 2 ],
                   [ @ledger, @group, @squad, @today + 3 ], [ @till, @stream, @pod, @today + 3 ] ],
                 written.drop(1).map { [ it.data[:unit_id], it.data[:previous_level_id], it.data[:level_id], Date.iso8601(it.data[:effective_on]) ] }
  end

  should "ask what each unit becomes while the structure stood declared, and keep the refusals of a move with no withdrawn conversion" do
    error = assert_raises(RuntimeError) { move(conversion: {}) }
    assert_equal "Say what Pod and Squad units become while Payments's structure stood declared, from #{@today + 2}", error.message

    error = assert_raises(RuntimeError) { move(conversion: { @squad => @group }) }
    assert_equal "Say what Pod units become while Payments's structure stood declared, from #{@today + 2}", error.message

    refused = "Payments's structure was withdrawn on #{@today + 3}, so date the change then or later"
    assert_equal refused, assert_raises(RuntimeError) { move }.message
    error = assert_raises(RuntimeError) { as_tenant { @admin.move_unit(@ledger, @payments, effective_on: @today + 2, conversion: {}) } }
    assert_equal "Ledger stays in the organisation's structure, so the move takes no conversion", error.message
  end

  should "ask what each unit becomes while the structure stood withdrawn, when the rules above don't hold its type" do
    banded = declare_band_beneath_core

    error = assert_raises(RuntimeError) { move(unit: banded, conversion: { @band => @group }) }
    assert_equal "Say what Band units become while Payments's structure stood withdrawn, from #{@today + 3}", error.message

    move(unit: banded, conversion: { @band => @group }, withdrawn_conversion: { @band => @squad })
    assert_equal [ @group, @squad ], [ kind_on(banded, @today + 2), kind_on(banded, @today + 3) ]
  end

  should "refuse a conversion to a type the side's rules don't hold" do
    error = assert_raises(ArgumentError) { move(conversion: { @squad => @squad, @pod => @stream }) }
    assert_equal "The conversion names a unit type Payments's structure doesn't hold", error.message

    error = assert_raises(ArgumentError) { move(conversion: { @squad => @group, @pod => @stream }, withdrawn_conversion: { @squad => @group }) }
    assert_equal "The withdrawn conversion names a unit type the organisation's structure doesn't hold", error.message
  end

  should "refuse a type that can't sit beneath the parent on a withdrawn day" do
    error = assert_raises(RuntimeError) do
      move(conversion: { @squad => @group, @pod => @stream }, withdrawn_conversion: { @squad => @tribe, @pod => @squad })
    end
    assert_equal "These units wouldn't fit the organisation's structure on #{@today + 3}: Ledger (Tribe under Tribe)", error.message
  end

  should "type the units back on a day the structure was declared again" do
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group }, effective_on: @today + 5) }

    move(conversion: { @squad => @group, @pod => @stream })

    assert_equal [ @group, @squad, @group ], [ 2, 3, 5 ].map { kind_on(@ledger, @today + it) }
    assert_equal [ @payments, @payments ], [ @ledger, @till ].map { structure.structure_in_force(it) }
    assert_empty structure.misplaced_units
  end

  should "start on the withdrawn side for a move dated while the structure stood withdrawn" do
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group }, effective_on: @today + 5) }

    move(on: @today + 4, conversion: { @squad => @group, @pod => @stream })

    assert_equal [ [ @payments, @squad ], [ @ledger, @pod ] ], stood(@today + 4)
    assert_equal [ [ @payments, @group ], [ @ledger, @stream ] ], stood(@today + 5)
    moved = event_store.read.of_type(OrgGraph::Events::UnitMoved).backward.first
    assert_equal [ @payments, { @squad => @squad, @pod => @pod } ], [ moved.data[:structure_joined_id], moved.data[:conversion].transform_keys(&:to_s) ]
  end

  should "refuse a span whose declared days had other rules, naming the day to date it from" do
    other = [ { level_id: SecureRandom.uuid_v7, name: "Guild", parent_level_ids: [], top: true } ]
    as_tenant { @admin.declare_structure(@payments, levels: other, conversion: { @squad => other.first[:level_id] }, effective_on: @today + 5) }

    error = assert_raises(RuntimeError) { move(conversion: { @squad => @group, @pod => @stream }) }
    assert_equal "Payments's structure had other rules from #{@today + 5}, so date the move then or later", error.message
  end

  should "refuse a span whose withdrawn days answered to other rules above, naming the day to date it from" do
    as_tenant do
      @system.define_taxonomy([ { level_id: @tribe, name: "Tribe" }, { level_id: @squad, name: "Squad" }, { level_id: @pod, name: "Pod" },
                                { level_id: SecureRandom.uuid_v7, name: "Cell" } ], effective_on: @today + 4)
    end

    error = assert_raises(RuntimeError) { move(conversion: { @squad => @group, @pod => @stream }) }
    assert_equal "The rules above Payments's structure changed on #{@today + 4}, so date the move then or later", error.message
  end

  should "refuse a span in which a structure further above was withdrawn, naming the day" do
    cell, aisle = Array.new(2) { SecureRandom.uuid_v7 }
    area = create_unit("Area", @tribe)
    as_tenant { @admin.declare_structure(area, levels: [ { level_id: cell, name: "Cell", parent_level_ids: [ cell ], top: true } ], conversion: {}, effective_on: @today) }
    shop = create_unit("Shop", cell, parent_id: area)
    aisles = [ { level_id: aisle, name: "Aisle", parent_level_ids: [], top: true } ]
    as_tenant do
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 1)
      @admin.withdraw_structure(shop, conversion: {}, effective_on: @today + 3)
      @admin.withdraw_structure(area, conversion: { cell => @squad }, effective_on: @today + 4)
    end

    error = assert_raises(RuntimeError) do
      as_tenant { @admin.move_unit(@till, shop, effective_on: @today + 2, conversion: { @pod => aisle }, withdrawn_conversion: { @pod => cell }) }
    end
    assert_equal "The rules above Shop's structure changed on #{@today + 4}, so date the move then or later", error.message
  end

  should "refuse a change to the rules above dated on a withdrawn day the move typed, naming a day that takes it (#984)" do
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group }, effective_on: @today + 5) }
    move(conversion: { @squad => @group, @pod => @stream })

    error = assert_raises(RuntimeError) do
      as_tenant { @system.set_kind_parents(@squad, parent_ids: [ @squad ], top: true, effective_on: @today + 4) }
    end
    assert_equal "These units sat where this structure wouldn't allow after #{@today + 4}, so date it #{@today + 5} or later: " \
                 "Ledger (Squad under Tribe until #{@today + 5}), Hub (Squad under Tribe until #{@today + 5})", error.message
    as_tenant { @system.set_kind_parents(@squad, parent_ids: [ @squad ], top: true, effective_on: @today + 5) }
  end

  should "refuse to redefine a declared structure above on a withdrawn day the move typed, naming a day that takes it (#984)" do
    cell, aisle = Array.new(2) { SecureRandom.uuid_v7 }
    area = create_unit("Area", @tribe)
    as_tenant { @admin.declare_structure(area, levels: [ { level_id: cell, name: "Cell", parent_level_ids: [ cell ], top: true } ], conversion: {}, effective_on: @today) }
    shop = create_unit("Shop", cell, parent_id: area)
    stall = create_unit("Stall", cell, parent_id: area)
    aisles = [ { level_id: aisle, name: "Aisle", parent_level_ids: [], top: true } ]
    as_tenant do
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 1)
      @admin.withdraw_structure(shop, conversion: {}, effective_on: @today + 3)
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 5)
      @admin.move_unit(stall, shop, effective_on: @today + 2, conversion: { cell => aisle }, withdrawn_conversion: { cell => cell })
    end

    error = assert_raises(RuntimeError) do
      as_tenant { @admin.set_kind_parents(cell, parent_ids: [], top: true, effective_on: @today + 4, structure_unit_id: area) }
    end
    assert_equal "Stall changed on #{@today + 5}, so date this then or later", error.message
    as_tenant { @admin.set_kind_parents(cell, parent_ids: [], top: true, effective_on: @today + 5, structure_unit_id: area) }
  end

  should "hold a span across a move above the structure above, which leaves its rules as they are" do
    cell, aisle = Array.new(2) { SecureRandom.uuid_v7 }
    north, south = create_unit("North", @tribe), create_unit("South", @tribe)
    division = create_unit("Division", @squad, parent_id: north)
    area = create_unit("Area", @pod, parent_id: division)
    as_tenant { @admin.declare_structure(area, levels: [ { level_id: cell, name: "Cell", parent_level_ids: [ cell ], top: true } ], conversion: {}, effective_on: @today) }
    shop = create_unit("Shop", cell, parent_id: area)
    aisles = [ { level_id: aisle, name: "Aisle", parent_level_ids: [], top: true } ]
    as_tenant do
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 1)
      @admin.withdraw_structure(shop, conversion: {}, effective_on: @today + 3)
      @admin.move_unit(division, south, effective_on: @today + 4)
      @admin.move_unit(@till, shop, effective_on: @today + 2, conversion: { @pod => aisle }, withdrawn_conversion: { @pod => cell })
    end

    as_tenant { assert_equal [ [ shop, aisle ], [ shop, cell ] ], [ @today + 2, @today + 3 ].map { [ parent_on(@till, it), kind_on(@till, it) ] } }
  end

  should "refuse a span in which a unit above moved, when no structure sits above, naming the day" do
    aisle = SecureRandom.uuid_v7
    north, south = create_unit("North", @tribe), create_unit("South", @tribe)
    division = create_unit("Division", @squad, parent_id: north)
    shop = create_unit("Shop", @pod, parent_id: division)
    as_tenant do
      @admin.declare_structure(shop, levels: [ { level_id: aisle, name: "Aisle", parent_level_ids: [], top: true } ], conversion: {},
                                     effective_on: @today + 1)
      @admin.withdraw_structure(shop, conversion: {}, effective_on: @today + 3)
      @admin.move_unit(division, south, effective_on: @today + 4)
    end

    error = assert_raises(RuntimeError) do
      as_tenant { @admin.move_unit(@till, shop, effective_on: @today + 2, conversion: { @pod => aisle }, withdrawn_conversion: { @pod => @pod }) }
    end
    assert_equal "The rules above Shop's structure changed on #{@today + 4}, so date the move then or later", error.message
  end

  should "need the right to change the structure above for the days the structure stood withdrawn" do
    cell, aisle, bit = Array.new(3) { SecureRandom.uuid_v7 }
    area = create_unit("Area", @tribe)
    as_tenant { @admin.declare_structure(area, levels: [ { level_id: cell, name: "Cell", parent_level_ids: [ cell ], top: true } ], conversion: {}, effective_on: @today) }
    shop, bench = create_unit("Shop", cell, parent_id: area), create_unit("Bench", cell, parent_id: area)
    as_tenant { @admin.declare_structure(bench, levels: [ { level_id: bit, name: "Bit", parent_level_ids: [], top: true } ], conversion: {}, effective_on: @today) }
    bolt = create_unit("Bolt", bit, parent_id: bench)
    aisles = [ { level_id: aisle, name: "Aisle", parent_level_ids: [], top: true } ]
    as_tenant do
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 1)
      @admin.withdraw_structure(shop, conversion: {}, effective_on: @today + 3)
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 5)
    end
    conversions = { conversion: { bit => aisle }, withdrawn_conversion: { bit => cell } }

    error = assert_raises(OrgGraph::Authorization::Refused) do
      as_tenant { owner_of(shop, bench).move_unit(bolt, shop, effective_on: @today + 2, **conversions) }
    end
    assert_equal "You need the right to change both structures to move a unit between them", error.message

    as_tenant { @admin.move_unit(bolt, shop, effective_on: @today + 2, **conversions) }
    assert_equal [ aisle, cell, aisle ], [ 2, 3, 5 ].map { kind_on(bolt, @today + it) }
  end

  should "find the structure a move holds across by the tree on its date, and date it after a parent's later move" do
    as_tenant { @admin.move_unit(@hub, @core, effective_on: Date.current + 10) }

    error = assert_raises(RuntimeError) do
      as_tenant { @admin.move_unit(@till, @hub, effective_on: @today + 2, conversion: { @pod => @stream }, withdrawn_conversion: {}) }
    end
    assert_equal "Hub last changed on #{Date.current + 10}, so date the move then or later", error.message
  end

  should "read the rules above as they stood on the first withdrawn day, unchanged by a later type there (#983)" do
    as_tenant { @system.add_level(@band, "Band", effective_on: @today + 5) }

    as_tenant do
      loaded = structure
      withdrawn = loaded.withdrawn_rules_held_across(@ledger, @payments, @today + 2)
      assert_equal %w[Tribe Squad Pod], withdrawn.rules.kinds.map(&:name)
      assert_equal [ @squad, @pod ], withdrawn.fitting_kind_ids
      assert_equal [ @pod ], loaded.withdrawn_rules_held_across(@ledger, @hub, @today + 2).fitting_kind_ids
      assert_includes loaded.taxonomy.kinds.map(&:name), "Band"
      assert_nil loaded.withdrawn_rules_held_across(@ledger, @payments, @today + 4)
      assert_nil loaded.withdrawn_rules_held_across(@ledger, @core, @today + 2)
    end
  end

  should "offer the withdrawn days only the types that fit beneath the parent on each of them (#983)" do
    as_tenant do
      @admin.change_unit_kind(@hub, @pod, effective_on: @today + 6)
      @admin.change_unit_kind(@payments, @squad, effective_on: @today + 6)
    end

    assert_equal [ @pod ], as_tenant { structure.withdrawn_rules_held_across(@ledger, @payments, @today + 2) }.fitting_kind_ids
  end

  should "leave out of the withdrawn days' choices a type an HRIS supplies now (#983)" do
    squad = @squad
    as_tenant do
      loaded = structure
      loaded.define_singleton_method(:level_provider) { |id| id == squad ? "hibob" : OrgGraph::Taxonomy::ESPALIA }

      assert_equal [ @tribe, @pod ], loaded.withdrawn_rules_held_across(@ledger, @payments, @today + 2).changeable_kind_ids
    end
  end

  should "read the declared days' rules from the structure as it stood, though it stands withdrawn today (#988)" do
    as_tenant do
      loaded = structure
      declared = loaded.declared_rules_held_across(@ledger, @payments, @today + 2)
      assert_equal %w[Group Stream], declared.rules.kinds.map(&:name)
      assert_equal [ @group, @stream ], declared.changeable_kind_ids
      assert_equal [ @group ], declared.fitting_kind_ids
      assert_equal [ @stream ], loaded.declared_rules_held_across(@ledger, @hub, @today + 2).fitting_kind_ids
      assert_nil loaded.declared_rules_held_across(@ledger, @payments, @today + 4)
      assert_nil loaded.declared_rules_held_across(@ledger, @core, @today + 2)
    end
  end

  should "name a parent that isn't there, given a withdrawn conversion" do
    error = assert_raises(OrgGraph::StructureAggregate::UnitUnavailable) do
      as_tenant { @admin.move_unit(@ledger, SecureRandom.uuid_v7, effective_on: @today + 2, conversion: {}, withdrawn_conversion: {}) }
    end
    assert_equal "Parent unit not found", error.message
  end

  should "leave a move that holds within one set of rules to the checks it had" do
    error = assert_raises(ArgumentError) { move(on: @today + 3, withdrawn_conversion: { @squad => @squad }) }
    assert_equal "A withdrawn conversion is only for a move held across a withdrawal", error.message

    move(on: @today + 3)
    assert_equal [ @payments, @squad ], [ structure.unit(@ledger).parent_id, structure.unit(@ledger).level_id ]
  end

  should "refuse a withdrawn conversion for a move across a redefinition alone" do
    cell = SecureRandom.uuid_v7
    area = create_unit("Area", @tribe)
    as_tenant do
      @admin.declare_structure(area, levels: [ { level_id: cell, name: "Cell", parent_level_ids: [ cell ], top: true } ], conversion: {},
                                     effective_on: @today)
      @admin.add_level(SecureRandom.uuid_v7, "Bay", structure_unit_id: area, top: true, effective_on: @today + 3)
    end

    error = assert_raises(ArgumentError) do
      as_tenant { @admin.move_unit(@till, area, effective_on: @today + 2, conversion: { @pod => cell }, withdrawn_conversion: { @pod => @pod }) }
    end
    assert_equal "A withdrawn conversion is only for a move held across a withdrawal", error.message
  end

  should "change the move back on its own date, undoing each type change it wrote, and offer it before writing" do
    move(conversion: { @squad => @group, @pod => @stream })
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    cause = move_cause

    assert_nil as_tenant { handler.group_refusal(cause) }
    as_tenant { handler.change_back_group(cause) }

    [ 1, 2, 3, 9 ].each { assert_equal [ [ @core, @squad ], [ @ledger, @pod ] ], stood(@today + it) }
    assert_empty structure.misplaced_units
    written = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).backward.limit(5).to_a.reverse
    assert_equal [ @ledger, @core, @payments, (@today + 2).iso8601, @payments, nil ],
                 written.first.data.values_at(:unit_id, :parent_id, :previous_parent_id, :effective_on, :structure_left_id, :structure_joined_id)
    assert_equal [ [ @ledger, @group, @squad, @today + 2 ], [ @till, @stream, @pod, @today + 2 ],
                   [ @ledger, @squad, @squad, @today + 3 ], [ @till, @pod, @pod, @today + 3 ] ],
                 written.drop(1).map { [ it.data[:unit_id], it.data[:previous_level_id], it.data[:level_id], Date.iso8601(it.data[:effective_on]) ] }
    assert_empty as_tenant { OrgUnitActivity.where(cause_id: cause, changed_back_by_id: nil) }
    described = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@ledger), actor: admin_context).items.flat_map(&:parts).map(&:description) }
    assert_includes described, "Changed its type from Group to Squad"
    assert_includes described, "Kept its type, Squad"

    inverse = as_tenant { OrgUnitActivity.where(unit_id: @ledger, event_type: "UnitMoved").order(:position).last.cause_id }
    refused = "This changed back a move held across a withdrawal, so move the unit again instead"
    assert_equal refused, as_tenant { handler.group_refusal(inverse) }
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(inverse) } }.message
  end

  should "refuse to change the move back to a type an HRIS supplied on a day that type's change covers, writing nothing" do
    move(conversion: { @squad => @group, @pod => @stream })
    as_tenant do
      @system.hand_over_level(@tribe, "hibob", field: "work.tribe", matches: { @payments => "t-1", @core => "t-2" }, effective_on: @today + 5)
      @system.hand_over_level(@squad, "hibob", field: "work.squad", matches: { @ledger => "s-1", @hub => "s-2" }, effective_on: @today + 5)
      @system.hand_back_level(@squad, effective_on: @today + 6)
      @system.hand_back_level(@tribe, effective_on: @today + 6)
    end
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    refused = "Squad came from HiBob on #{@today + 5}, so no unit here can change to it"

    assert_equal refused, as_tenant { handler.group_refusal(move_cause) }
    written = event_store.read.count
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(move_cause) } }.message
    assert_equal written, event_store.read.count
  end

  should "refuse to change the move back once a unit it moved has left, naming it, writing nothing" do
    move(conversion: { @squad => @group, @pod => @stream })
    as_tenant { @admin.move_unit(@till, @core, effective_on: @today + 5) }
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    refused = "Till no longer sits beneath Ledger"

    assert_equal refused, as_tenant { handler.group_refusal(move_cause) }
    written = event_store.read.count
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(move_cause) } }.message
    assert_equal written, event_store.read.count
  end

  should "refuse to change the move back once a unit in a structure of its own moved, on a day the move retyped the unit above it" do
    bench = create_unit("Bench", @pod, parent_id: @ledger)
    bit = SecureRandom.uuid_v7
    bits = [ { level_id: bit, name: "Bit", parent_level_ids: [ bit ], top: true } ]
    as_tenant { @admin.declare_structure(bench, levels: bits, conversion: {}, effective_on: @today) }
    bolt, nut = create_unit("Bolt", bit, parent_id: bench), create_unit("Nut", bit, parent_id: bench)
    move(conversion: { @squad => @group, @pod => @stream })
    as_tenant { @admin.move_unit(bolt, nut, effective_on: @today + 3) }

    refused = "Bolt changed on #{@today + 3}, so change that back first"
    assert_equal refused, as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).group_refusal(move_cause) }
  end

  should "refuse to change back a withdrawal a move held across, naming the units, until the move comes back" do
    move(conversion: { @squad => @group, @pod => @stream })
    withdrawal = as_tenant { OrgUnitActivity.where(unit_id: @payments, subject: "structure").order(:position).last.cause_id }
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    refused = "Ledger and Till moved into Payments's structure across this change, so change that move back first"

    assert_equal refused, as_tenant { handler.group_refusal(withdrawal) }
    written = event_store.read.count
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(withdrawal) } }.message
    assert_equal written, event_store.read.count

    as_tenant { handler.change_back_group(move_cause) }
    assert_nil as_tenant { handler.group_refusal(withdrawal) }
  end

  should "need the right to change the structure the move held across to change it back, though the tree today doesn't show it" do
    cell, aisle, bit = Array.new(3) { SecureRandom.uuid_v7 }
    area = create_unit("Area", @tribe)
    as_tenant { @admin.declare_structure(area, levels: [ { level_id: cell, name: "Cell", parent_level_ids: [ cell ], top: true } ], conversion: {}, effective_on: @today) }
    shop, bench = create_unit("Shop", cell, parent_id: area), create_unit("Bench", cell, parent_id: area)
    as_tenant { @admin.declare_structure(bench, levels: [ { level_id: bit, name: "Bit", parent_level_ids: [], top: true } ], conversion: {}, effective_on: @today) }
    bolt = create_unit("Bolt", bit, parent_id: bench)
    aisles = [ { level_id: aisle, name: "Aisle", parent_level_ids: [], top: true } ]
    as_tenant do
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 1)
      @admin.withdraw_structure(shop, conversion: {}, effective_on: @today + 3)
      @admin.declare_structure(shop, levels: aisles, conversion: {}, effective_on: @today + 5)
      @admin.move_unit(bolt, shop, effective_on: @today + 2, conversion: { bit => aisle }, withdrawn_conversion: { bit => cell })
    end
    cause = as_tenant { OrgUnitActivity.where(unit_id: bolt, event_type: "UnitMoved").order(:position).last.cause_id }
    as_tenant { assert_equal [ shop, bench ], [ structure.structure_left_by(bolt), structure.structure_joined_beneath(bench) ] }

    handler = OrgGraph::ChangeBackHandler.new(actor: owner_of(shop, bench).instance_variable_get(:@actor))
    refused = "You need the right to change both structures to move a unit between them"
    assert_equal refused, as_tenant { handler.group_refusal(cause) }
    written = event_store.read.count
    assert_equal refused, assert_raises(OrgGraph::Authorization::Refused) { as_tenant { handler.change_back_group(cause) } }.message
    assert_equal written, event_store.read.count

    declared_again = as_tenant { OrgUnitActivity.where(unit_id: shop, subject: "structure").order(:position).last.cause_id }
    assert_equal "Bolt moved into Shop's structure across this change, so change that move back first",
                 as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).group_refusal(declared_again) }

    as_tenant { OrgGraph::ChangeBackHandler.new(actor: owner_of(area).instance_variable_get(:@actor)).change_back_group(cause) }
    assert_equal [ [ bench, bit ] ] * 3, [ 2, 3, 5 ].map { [ parent_on(bolt, @today + it), kind_on(bolt, @today + it) ] }
  end

  should "change the move back once a later move of the unit it left is changed back" do
    as_tenant { @admin.move_unit(@till, @hub, effective_on: @today + 2, conversion: { @pod => @stream }, withdrawn_conversion: {}) }
    held = as_tenant { OrgUnitActivity.where(unit_id: @till, event_type: "UnitMoved").order(:position).last.cause_id }
    area = create_unit("Area", @tribe)
    as_tenant { @admin.move_unit(@ledger, area, effective_on: @today + 5) }
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    assert_equal "Ledger changed on #{@today + 5}, so change that back first", as_tenant { handler.group_refusal(held) }

    as_tenant { handler.change_back_group(move_cause) }
    assert_nil as_tenant { handler.group_refusal(held) }
    as_tenant { handler.change_back_group(held) }
    [ 2, 3, 9 ].each { assert_equal [ [ @core, @squad ], [ @ledger, @pod ] ], stood(@today + it) }
  end

  should "name the move held across a withdrawal once the units it moved have left the structure" do
    move(conversion: { @squad => @group, @pod => @stream })
    as_tenant { @admin.move_unit(@ledger, @core, effective_on: @today + 5) }
    withdrawal = as_tenant { OrgUnitActivity.where(unit_id: @payments, subject: "structure").order(:position).last.cause_id }
    handler = OrgGraph::ChangeBackHandler.new(actor: admin_context)
    refused = "Ledger and Till moved into Payments's structure across this change, so change that move back first"

    assert_equal refused, as_tenant { handler.group_refusal(withdrawal) }
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(withdrawal) } }.message
  end

  should "refuse to change the move back once a unit in a structure of its own retired, ending on a day the move retyped the unit above it" do
    bench = create_unit("Bench", @pod, parent_id: @ledger)
    bit = SecureRandom.uuid_v7
    as_tenant { @admin.declare_structure(bench, levels: [ { level_id: bit, name: "Bit", parent_level_ids: [ bit ], top: true } ], conversion: {}, effective_on: @today) }
    bolt = create_unit("Bolt", bit, parent_id: bench)
    move(conversion: { @squad => @group, @pod => @stream })
    as_tenant { @admin.retire_unit(bolt, effective_on: @today + 2) }

    refused = "Bolt changed on #{@today + 3}, so change that back first"
    assert_equal refused, as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).group_refusal(move_cause) }
  end

  should "refuse to change the move back once the unit it moved moved again, on a day the move retyped it" do
    as_tenant { @admin.move_unit(@till, @hub, effective_on: @today + 2, conversion: { @pod => @stream }, withdrawn_conversion: {}) }
    held = as_tenant { OrgUnitActivity.where(unit_id: @till, event_type: "UnitMoved").order(:position).last.cause_id }
    as_tenant { @admin.move_unit(@till, @core, effective_on: @today + 3) }

    refused = "Till changed on #{@today + 3}, so change that back first"
    assert_equal refused, as_tenant { OrgGraph::ChangeBackHandler.new(actor: admin_context).group_refusal(held) }
  end

  private

  def move_cause = as_tenant { OrgUnitActivity.where(unit_id: @ledger, event_type: "UnitMoved").order(:position).last.cause_id }

  def move(unit: @ledger, on: @today + 2, **conversions)
    conversions[:withdrawn_conversion] ||= {} if conversions.key?(:conversion)
    as_tenant { @admin.move_unit(unit, @payments, effective_on: on, **conversions) }
  end

  # A unit of a type only Core's structure holds, so the rules above
  # Payments's have no type for it to keep.
  def declare_band_beneath_core
    as_tenant do
      @admin.declare_structure(@core, levels: [ { level_id: @band, name: "Band", parent_level_ids: [ @band ], top: true } ],
                                      conversion: { @squad => @band, @pod => @band }, effective_on: @today)
    end
    create_unit("Banded", @band, parent_id: @core)
  end

  def stood(day)
    as_tenant { [ @ledger, @till ].map { [ parent_on(it, day), kind_on(it, day) ] } }
  end

  def parent_on(unit_id, day) = structure.send(:parent_on, unit_id, day.iso8601)

  def kind_on(unit_id, day) = structure.send(:kind_on, unit_id, day.iso8601)

  def groups_and_streams
    [ { level_id: @group, name: "Group", parent_level_ids: [], top: true },
      { level_id: @stream, name: "Stream", parent_level_ids: [ @group ], top: false } ]
  end

  def owner_of(*unit_ids)
    as_tenant do
      person = create(:person, tenant: @tenant)
      OrgGraph::CommandHandler.new(actor: SYSTEM).record_person(person.id, provider: "espalia", effective_on: @today.iso8601,
                                                                           employment_status: "employed")
      unit_ids.each { @system.add_unit_owner(it, person.id, effective_on: @today) }
      tenant_user = create(:tenant_user, tenant: @tenant, role: :member, person:)
      OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: tenant_user.user, tenant_user:, person:))
    end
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
