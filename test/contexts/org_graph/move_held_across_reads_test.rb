# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"

class OrgGraph::MoveHeldAcrossReadsTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers

  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @context = admin_context
    @admin = OrgGraph::StructureCommandHandler.new(actor: @context)
    @today = Date.new(2026, 11, 1)
    travel_to Time.zone.parse("2026-11-10 09:00")
    @tribe, @squad, @pod, @group, @stream = Array.new(5) { SecureRandom.uuid_v7 }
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
    as_tenant { @admin.move_unit(@ledger, @payments, effective_on: @today + 2, conversion: { @squad => @group, @pod => @stream },
                                              withdrawn_conversion: {}) }
  end

  should "write the events the readers were proven against" do
    written = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).backward.limit(5).to_a.reverse

    assert_equal hand_published(move_id: written.first.event_id).map { [ it.class, it.data.as_json ] }, written.map { [ it.class, it.data.as_json ] }
  end

  should "leave each unit with the type the boundary gave it, beneath the unit it moved to" do
    as_tenant do
      assert_equal [ @squad, @pod ], [ @ledger, @till ].map { OrgUnit.find(it).level_id }
      assert_equal [ @payments, @ledger ], [ @ledger, @till ].map { OrgUnit.find(it).parent_id }
    end
    assert_equal [ nil, nil ], [ @ledger, @till ].map { structure.structure_in_force(it) }
    assert_empty structure.misplaced_units
  end

  should "show each unit's type and parent as they stood on each day" do
    assert_equal [ [ @core, @squad ], [ @ledger, @pod ] ], stood(@today + 1)
    assert_equal [ [ @payments, @group ], [ @ledger, @stream ] ], stood(@today + 2)
    assert_equal [ [ @payments, @squad ], [ @ledger, @pod ] ], stood(@today + 3)
  end

  should "record the move and both type changes in each unit's activity, in the order written" do
    as_tenant do
      ledger = OrgUnitActivity.for_unit(@ledger).reorder(:position).last(3).map { [ it.subject, it.before, it.after.except("conversion") ] }
      assert_equal [ [ "parent", { "parent_id" => @core }, { "parent_id" => @payments } ],
                     [ "level", { "level_id" => @squad }, { "level_id" => @group } ],
                     [ "level", { "level_id" => @group }, { "level_id" => @squad } ] ], ledger
    end
  end

  should "describe both type changes in the unit's activity feed" do
    described = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@ledger), actor: @context).items.flat_map(&:parts).map(&:description) }

    assert_includes described, "Changed its type from Squad to Group"
    assert_includes described, "Changed its type from Group to Squad"
  end

  should "name the type each unit last held in the structure it held across" do
    kinds = [ @group, @stream ].map { Struct.new(:id).new(it) }
    held = as_tenant { OrgGraph::UnitsOverview.new.last_held_among(OrgUnit.where(id: [ @ledger, @till ]).to_a, kinds) }

    assert_equal({ @ledger => @group, @till => @stream }, held)
  end

  should "let the structure aggregate take a later re-declaration, converting the units the move left there" do
    as_tenant do
      @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group, @pod => @stream }, effective_on: @today + 5)

      assert_equal [ @group, @stream ], [ @ledger, @till ].map { OrgUnit.find(it).level_id }
    end
    declared = event_store.read.of_type(OrgGraph::Events::TaxonomyDefined).backward.first
    assert_equal({ @squad => @group, @pod => @stream }, declared.data[:conversion].transform_keys(&:to_s))
  end

  should "rebuild every reader's tables as the live writes left them" do
    [ OrgGraph::Projections::Structure, OrgGraph::Projections::History, OrgGraph::Projections::UnitActivity ].each do |projection|
      before = snapshot_read_models(projection, @tenant)
      as_tenant { projection.reset!(tenant: @tenant) }
      Projections::Replayer.replay(projection_class: projection, tenant: @tenant)

      assert_equal before, snapshot_read_models(projection, @tenant), projection.name
    end
  end

  private

  # The move and each unit's type change on its own day, then each one's type
  # change again on the day the structure was withdrawn, as first published
  # by hand to prove the readers before the command wrote them.
  def hand_published(move_id:)
    moved_by_id = nil
    retype = lambda do |id, from, to, day|
      OrgGraph::Events::UnitKindChanged.new(data: { unit_id: id, level_id: to, previous_level_id: from, provider: "espalia",
                                                    effective_on: day.iso8601, kind_changed_by_id: moved_by_id, move_id: })
    end
    [
      OrgGraph::Events::UnitMoved.new(data: { unit_id: @ledger, parent_id: @payments, previous_parent_id: @core, provider: "espalia",
                                              effective_on: (@today + 2).iso8601, moved_by_id:, conversion: { @squad => @group, @pod => @stream },
                                              structure_left_id: nil, structure_joined_id: @payments }),
      retype.(@ledger, @squad, @group, @today + 2), retype.(@till, @pod, @stream, @today + 2),
      retype.(@ledger, @group, @squad, @today + 3), retype.(@till, @stream, @pod, @today + 3)
    ]
  end

  def stood(day)
    units = as_tenant { OrgGraph::AsOf.new(context: @context, date: day).call }.units.index_by(&:id)
    [ @ledger, @till ].map { [ units.fetch(it).parent_id, units.fetch(it).level_id ] }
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
