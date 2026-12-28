# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"

class OrgGraph::StructureWithdrawalTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers

  SYSTEM = OrgGraph::Authorization::SYSTEM
  DAYS = (Date.new(2026, 3, 1)..Date.new(2026, 3, 12)).map(&:iso8601).freeze

  setup do
    @tenant = create(:tenant)
    travel_to Time.zone.parse("2026-03-20 09:00")
    @tribe, @squad, @group = Array.new(3) { SecureRandom.uuid_v7 }
    @payments, @core, @checkout = Array.new(3) { SecureRandom.uuid_v7 }
    as_tenant do
      structure.add_level(@tribe, "Tribe", effective_on: "2026-03-01")
      structure.add_level(@group, "Group", effective_on: "2026-03-01")
      structure.add_level(@squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: "2026-03-01")
      structure.create_unit(@payments, "Payments", level_id: @tribe, effective_on: "2026-03-01")
      structure.create_unit(@core, "Core", level_id: @tribe, effective_on: "2026-03-01")
      structure.create_unit(@checkout, "Checkout", level_id: @squad, parent_id: @payments, effective_on: "2026-03-01")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def state(value)
    case value
    when Hash then value.to_h { |key, item| [ state(key), state(item) ] }
    when Array then value.map { state(it) }
    when Set then value.map { state(it) }.sort_by(&:to_s)
    when Struct, Data then [ value.class.name, state(value.to_h) ]
    when String, Symbol, Numeric, Date, Time, true, false, nil then value
    else [ value.class.name, (value.instance_variables - %i[@unpublished_events @version]).sort.to_h { [ it, state(value.instance_variable_get(it)) ] } ]
    end
  end

  def structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
  public :structure

  def directly(&) = OrgGraph::Repository.new.with_structure(&)

  def last_ids(count) = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream).backward.limit(count).map(&:event_id)

  def kinds(level_id, changed_back_id) = { @checkout => { level_id:, changed_back_id: } }

  def last_id = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream).last.event_id

  def aggregate(fresh: false)
    OrgGraph::StructureCache.clear if fresh
    OrgGraph::Repository.new.load_structure
  end

  def read(aggregate, unit_id)
    { parents: DAYS.map { aggregate.send(:parent_on, unit_id, it) }, kinds: DAYS.map { aggregate.send(:kind_on, unit_id, it) },
      changed_on: aggregate.unit_changed_on(unit_id) }
  end

  def reads(aggregate)
    [ @payments, @core, @checkout ].to_h { [ it, read(aggregate, it) ] }
      .merge(structures: aggregate.instance_variable_get(:@structure_changed_on).slice(@core).compact, rows: unit_rows)
  end

  def unit_rows = OrgUnit.where(id: [ @payments, @core, @checkout ]).order(:id).pluck(:id, :parent_id, :parent_effective_on, :level_id)

  def assert_rebuilds
    live = snapshot_read_models(OrgGraph::Projections::Structure, @tenant)
    OrgGraph::Projections::Structure.reset!(tenant: @tenant)
    Projections::Replayer.replay(projection_class: OrgGraph::Projections::Structure, tenant: @tenant)
    assert_equal live, snapshot_read_models(OrgGraph::Projections::Structure, @tenant)
  end

  def assert_rebuilds_twice_on_one_instance
    live = snapshot_read_models(OrgGraph::Projections::Structure, @tenant)
    projection = OrgGraph::Projections::Structure.new
    OrgGraph::Projections::Structure.stub(:new, -> { projection }) do
      2.times do
        OrgGraph::Projections::Structure.reset!(tenant: @tenant)
        Projections::Replayer.replay(projection_class: OrgGraph::Projections::Structure, tenant: @tenant)
        assert_equal live, snapshot_read_models(OrgGraph::Projections::Structure, @tenant)
      end
    end
  end

  # Makes the change on 2 March, changes it back on 8 March and restores it on 10 March, then changes it back on its
  # own day.
  def withdraw(changed, was)
    yield changed, "2026-03-02", nil
    original = last_id
    yield was, "2026-03-08", original
    yield changed, "2026-03-10", last_id
    yield was, "2026-03-02", original
  end

  should "withdraw a move restored on a later day, and every change back traced to it" do
    as_tenant do
      before = reads(aggregate)
      withdraw(@core, @payments) { |to, on, changed_back_id| structure.move_unit(@checkout, to, effective_on: on, changed_back_id:) }

      assert_equal before, reads(aggregate)
      assert_equal before, reads(aggregate(fresh: true))
      assert_rebuilds
      structure.retire_unit(@core, effective_on: "2026-03-03")
      assert OrgUnit.find(@core).retired_on
    end
  end

  should "withdraw a type change restored on a later day, and every change back traced to it" do
    as_tenant do
      before = reads(aggregate)
      withdraw(@group, @tribe) { |to, on, changed_back_id| structure.change_unit_kind(@core, to, effective_on: on, changed_back_id:) }

      assert_equal before, reads(aggregate)
      assert_equal before, reads(aggregate(fresh: true))
      assert_rebuilds
    end
  end

  should "withdraw a move into another structure, its type changes, and the day it changed each structure" do
    lane = SecureRandom.uuid_v7
    as_tenant do
      lanes = [ { level_id: lane, name: "Lane", parent_level_ids: [], top: true } ]
      directly { it.declare_structure(@core, levels: lanes, conversion: {}, effective_on: "2026-03-01") }
      before = reads(aggregate)
      directly { it.move_unit(@checkout, @core, effective_on: "2026-03-02", conversion: { @squad => lane }) }
      moved, retyped = last_ids(2).reverse
      directly { it.change_move_back(@checkout, @payments, kinds: kinds(@squad, retyped), changed_back_id: moved, effective_on: "2026-03-08") }
      back, retyped_back = last_ids(2).reverse
      directly { it.change_move_back(@checkout, @core, kinds: kinds(lane, retyped_back), changed_back_id: back, effective_on: "2026-03-10") }
      assert_equal "2026-03-10", aggregate.instance_variable_get(:@structure_changed_on)[@core]
      directly { it.change_move_back(@checkout, @payments, kinds: kinds(@squad, retyped), changed_back_id: moved, effective_on: "2026-03-02") }

      assert_equal before, reads(aggregate)
      assert_equal before, reads(aggregate(fresh: true))
      assert_rebuilds
      assert_rebuilds_twice_on_one_instance
      directly { it.withdraw_structure(@core, conversion: {}, effective_on: "2026-03-03") }
    end
  end

  should "give a move's change back its own outcome when a type change it names is not in the log" do
    lane = SecureRandom.uuid_v7
    as_tenant do
      lanes = [ { level_id: lane, name: "Lane", parent_level_ids: [], top: true } ]
      directly { it.declare_structure(@core, levels: lanes, conversion: {}, effective_on: "2026-03-01") }
      directly { it.move_unit(@checkout, @core, effective_on: "2026-03-02", conversion: { @squad => lane }) }
      moved, retyped = last_ids(2).reverse
      directly { it.change_move_back(@checkout, @payments, kinds: kinds(@squad, retyped), changed_back_id: moved, effective_on: "2026-03-08") }
      back, retyped_back = last_ids(2).reverse
      directly { it.change_move_back(@checkout, @core, kinds: kinds(lane, retyped_back), changed_back_id: back, effective_on: "2026-03-10") }
      before = reads(aggregate)

      unknown = kinds(@squad, SecureRandom.uuid)
      assert_raises(RuntimeError, match: "Checkout changed on 2026-03-10, so date the move then or later") do
        directly { it.change_move_back(@checkout, @payments, kinds: unknown, changed_back_id: moved, effective_on: "2026-03-02") }
      end
      assert_equal before, reads(aggregate)
    end
  end

  should "fill the withdrawal log the same live, from the stream and through the cache" do
    cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 8, max_entry_bytes: 16.megabytes)
    event_store = Rails.configuration.event_store
    stream = as_tenant { EventStreamNaming.org_structure_stream }
    store = AggregateRoot::Repository.new(event_store)
    live = store.load(OrgGraph::StructureAggregate.new, stream)
    as_tenant { cache.load(event_store, stream) }
    step = lambda do |&command|
      as_tenant do
        event_store.with_metadata(tenant_id: @tenant.id) do
          command.(live)
          live.unpublished_events.to_a.last.event_id.tap { store.store(live, stream) }
        end
      end
    end

    moved = step.() { it.move_unit(@checkout, @core, effective_on: "2026-03-02") }
    back = step.() { it.move_unit(@checkout, @payments, effective_on: "2026-03-08", changed_back_id: moved) }
    step.() { it.move_unit(@checkout, @core, effective_on: "2026-03-10", changed_back_id: back) }
    withdrawal = step.() { it.move_unit(@checkout, @payments, effective_on: "2026-03-02", changed_back_id: moved) }
    step.() { it.move_unit(@checkout, @core, effective_on: "2026-03-02", changed_back_id: withdrawal) }
    retyped = step.() { it.change_unit_kind(@payments, @group, effective_on: "2026-03-11") }
    step.() { it.change_unit_kind(@payments, @tribe, effective_on: "2026-03-11", changed_back_id: retyped) }

    replayed = store.load(OrgGraph::StructureAggregate.new, stream)
    cached = as_tenant { cache.load(event_store, stream) }
    [ live, replayed, cached ].each(&:taxonomy)

    assert_equal [ @core, @payments, @core ], %w[2026-03-07 2026-03-09 2026-03-10].map { live.send(:parent_on, @checkout, it) }
    assert_equal [ state(live) ] * 2, [ state(replayed), state(cached) ]
    assert_not_empty live.instance_variable_get(:@changes)
  end

  should "keep a change changed back on a later day, as no withdrawal" do
    as_tenant do
      structure.move_unit(@checkout, @core, effective_on: "2026-03-02")
      structure.move_unit(@checkout, @payments, effective_on: "2026-03-08", changed_back_id: last_id)

      assert_equal [ @core, @payments ], [ "2026-03-07", "2026-03-08" ].map { aggregate(fresh: true).send(:parent_on, @checkout, it) }
      assert_equal Date.new(2026, 3, 8), aggregate.unit_changed_on(@core)
    end
  end

  context "a creation changed back on its own day" do
    setup do
      @basket, @aisle = Array.new(2) { SecureRandom.uuid_v7 }
      @person = SecureRandom.uuid_v7
      as_tenant do
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: "2026-03-02")
        @creation_id = last_id
      end
    end

    {
      "rename" => [ ->(test) { test.structure.rename_unit(test.basket, "Trolley", effective_on: "2026-03-05") },
                    ->(test, id) { test.structure.rename_unit(test.basket, "Basket", effective_on: "2026-03-05", changed_back_id: id) } ],
      "owner added" => [ ->(test) { test.structure.add_unit_owner(test.basket, test.person, effective_on: "2026-03-05") },
                         ->(test, id) { test.structure.remove_unit_owner(test.basket, test.person, effective_on: "2026-03-05", changed_back_id: id) } ],
      "type change" => [ ->(test) { test.structure.change_unit_kind(test.basket, test.group_id, effective_on: "2026-03-05") },
                         ->(test, id) { test.structure.change_unit_kind(test.basket, test.squad_id, effective_on: "2026-03-05", changed_back_id: id) } ]
    }.each do |change, (write, write_back)|
      should "refuse to retire on the unit's first day while a later #{change} still stands" do
        as_tenant { instance_exec(self, &write) }
        error = assert_raises(RuntimeError) do
          as_tenant { structure.retire_unit(@basket, effective_on: "2026-03-02", changed_back_id: @creation_id) }
        end

        assert_equal "A unit can't retire before its last change on 2026-03-05", error.message
      end

      should "retire on the unit's first day once the later #{change} is changed back on its own day" do
        as_tenant do
          instance_exec(self, &write)
          instance_exec(self, last_id, &write_back)
          structure.retire_unit(@basket, effective_on: "2026-03-02", changed_back_id: @creation_id)
        end

        assert as_tenant { aggregate(fresh: true).instance_variable_get(:@units)[@basket].never_live }
      end
    end

    should "date no last change of its parent by a sub-unit created and retired on its own first day" do
      as_tenant do
        structure.create_unit(@aisle, "Aisle", level_id: @squad, parent_id: @core, effective_on: "2026-03-06")
        structure.retire_unit(@aisle, effective_on: "2026-03-06", changed_back_id: last_id)
      end

      assert_equal Date.new(2026, 3, 2), as_tenant { aggregate(fresh: true).unit_changed_on(@core) }
      assert_equal Date.new(2026, 3, 2), as_tenant { aggregate.unit_changed_on(@core) }
    end

    should "date its parent's last change again once that sub-unit's retirement is changed back" do
      as_tenant do
        structure.create_unit(@aisle, "Aisle", level_id: @squad, parent_id: @core, effective_on: "2026-03-06")
        structure.retire_unit(@aisle, effective_on: "2026-03-06", changed_back_id: last_id)
        structure.change_retirement_back(@aisle, effective_on: "2026-03-06", changed_back_id: last_id)
      end

      assert_equal Date.new(2026, 3, 6), as_tenant { aggregate(fresh: true).unit_changed_on(@core) }
    end
  end

  attr_reader :basket, :person

  def group_id = @group

  def squad_id = @squad
end
