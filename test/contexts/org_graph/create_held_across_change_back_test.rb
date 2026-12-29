# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"

class OrgGraph::CreateHeldAcrossChangeBackTest < ActiveSupport::TestCase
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
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: {}, effective_on: @today + 1) }
    @hub = create_unit("Hub", @group, parent_id: @payments, on: @today + 1)
    as_tenant { @admin.withdraw_structure(@payments, conversion: { @group => @squad, @stream => @pod }, effective_on: @today + 3) }
  end

  should "change the creation back with its type change, as one change on its own date, so the unit was never made" do
    fold = create_fold
    written = event_store.read.count

    as_tenant { handler.change_back_group(cause_of(fold)) }

    kind, retired = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).to_a.last(event_store.read.count - written)
    created, retyped = activity(fold)
    assert_equal [ fold, @squad, @group, (@today + 3).iso8601, retyped.event_id ],
                 kind.data.values_at(:unit_id, :previous_level_id, :level_id, :effective_on, :changed_back_id)
    assert_equal [ fold, (@today + 2).iso8601, created.event_id ], retired.data.values_at(:unit_id, :effective_on, :changed_back_id)
    assert [ created, retyped ].all? { it.reload.changed_back? }
    assert structure.unit(fold).never_live
    assert_empty structure.misplaced_units
    assert_not [ @today + 2, @today + 3 ].any? { |day| stood_on(day).include?(fold) }
  end

  should "undo each type change on its own day, newest first, for a creation held across a declaration again" do
    as_tenant { @admin.declare_structure(@payments, levels: groups_and_streams, conversion: { @squad => @group }, effective_on: @today + 5) }
    fold = create_fold
    written = event_store.read.count

    as_tenant { handler.change_back_group(cause_of(fold)) }

    back = event_store.read.stream(as_tenant { EventStreamNaming.org_structure_stream }).to_a.last(event_store.read.count - written)
    assert_equal [ [ "OrgGraph::Events::UnitKindChanged", (@today + 5).iso8601, @squad ],
                   [ "OrgGraph::Events::UnitKindChanged", (@today + 3).iso8601, @group ],
                   [ "OrgGraph::Events::UnitRetired", (@today + 2).iso8601, nil ] ],
                 back.map { [ it.event_type, it.data[:effective_on], it.data[:level_id] ] }
    assert structure.unit(fold).never_live
  end

  should "offer the change back, and no change back of the type change alone" do
    fold = create_fold
    _, retyped = activity(fold)

    assert_nil as_tenant { handler.group_refusal(cause_of(fold)) }
    refused = "This came with creating Fold across a withdrawal, so change that creation back instead"
    assert_equal refused, as_tenant { handler.refusal(retyped) }
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back(retyped) } }.message
  end

  should "need the right to change both structures, as the creation did" do
    fold = create_fold
    owner = owner_context(@payments)
    refused = "You need the right to change both structures to create a unit across a withdrawal"

    assert_equal refused, as_tenant { OrgGraph::ChangeBackHandler.new(actor: owner).group_refusal(cause_of(fold)) }
    written = event_store.read.count
    error = assert_raises(OrgGraph::Authorization::Refused) { as_tenant { OrgGraph::ChangeBackHandler.new(actor: owner).change_back_group(cause_of(fold)) } }
    assert_equal refused, error.message
    assert_equal written, event_store.read.count
  end

  should "refuse once the unit has changed since, naming it" do
    fold = create_fold
    as_tenant { @admin.rename_unit(fold, "Folded", effective_on: @today + 4) }
    refused = "Folded has changed since it was created, so its creation can't be changed back"

    assert_equal refused, as_tenant { handler.group_refusal(cause_of(fold)) }
    written = event_store.read.count
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(cause_of(fold)) } }.message
    assert_equal written, event_store.read.count
  end

  should "refuse a change back dated other than the creation's own day" do
    fold = create_fold

    error = assert_raises(RuntimeError) { as_tenant { handler.change_back_group(cause_of(fold), effective_on: (@today + 4).iso8601) } }
    assert_equal "A creation held across a withdrawal changes back on its own date, #{(@today + 2).iso8601}", error.message
  end

  should "change the crossed withdrawal back only once the creation has been" do
    fold = create_fold
    withdrawal = as_tenant { OrgUnitActivity.where(unit_id: @payments, subject: "structure").order(:position).last.cause_id }

    assert_equal "Fold was created beneath Payments's structure across this change, so change that creation back first",
                 as_tenant { handler.group_refusal(withdrawal) }
    as_tenant { handler.change_back_group(cause_of(fold)) }

    assert_nil as_tenant { handler.group_refusal(withdrawal) }
    as_tenant { handler.change_back_group(withdrawal) }
    assert_equal @payments, structure.structure_in_force(@hub)
  end

  should "refuse to change the change back back, as bringing the unit back would skip the held creation's checks" do
    fold = create_fold
    as_tenant { handler.change_back_group(cause_of(fold)) }
    inverse = as_tenant { OrgUnitActivity.where(unit_id: fold).where.not(changes_back_id: nil).first }
    refused = "This changed back a unit created across a withdrawal, so create it again instead"

    assert_equal refused, as_tenant { handler.group_refusal(inverse.cause_id) }
    written = event_store.read.count
    assert_equal refused, assert_raises(RuntimeError) { as_tenant { handler.change_back_group(inverse.cause_id) } }.message
    as_tenant { OrgUnitActivity.where(cause_id: inverse.cause_id).find_each { assert_equal refused, handler.refusal(it) } }
    assert_equal written, event_store.read.count
  end

  should "change the creation back with a retirement from the same request" do
    request = OrgGraph::StructureCommandHandler.new(actor: @context, cause_id: "request-1")
    fold = SecureRandom.uuid_v7
    as_tenant do
      request.create_unit(fold, "Fold", level_id: @group, parent_id: @payments, effective_on: @today + 2, withdrawn_level_id: @squad)
      request.retire_unit(@hub, effective_on: @today + 4)
    end

    assert_nil as_tenant { handler.group_refusal("request-1") }
    as_tenant { handler.change_back_group("request-1") }

    assert structure.unit(fold).never_live
    assert_nil structure.unit(@hub).retired_on
  end

  should "change the creation back with a later rename from the same request" do
    request = OrgGraph::StructureCommandHandler.new(actor: @context, cause_id: "request-1")
    fold = SecureRandom.uuid_v7
    as_tenant do
      request.create_unit(fold, "Fold", level_id: @group, parent_id: @payments, effective_on: @today + 2, withdrawn_level_id: @squad)
      request.rename_unit(fold, "Folded", effective_on: @today + 4)
    end

    assert_nil as_tenant { handler.group_refusal("request-1") }
    as_tenant { handler.change_back_group("request-1") }

    assert structure.unit(fold).never_live
  end

  should "change the creation back on its own once the rest of its request has been" do
    request = OrgGraph::StructureCommandHandler.new(actor: @context, cause_id: "request-1")
    fold = SecureRandom.uuid_v7
    as_tenant do
      request.create_unit(fold, "Fold", level_id: @group, parent_id: @payments, effective_on: @today + 2, withdrawn_level_id: @squad)
      request.rename_unit(fold, "Folded", effective_on: @today + 4)
    end
    rows = as_tenant { OrgUnitActivity.caused_by("request-1").to_a }
    as_tenant { handler.change_back(rows.find { it.event_type == "UnitRenamed" }) }
    creation = rows.find { it.event_type == "UnitCreated" }.reload

    assert_nil as_tenant { handler.refusal(creation) }
    as_tenant { handler.change_back(creation) }

    assert structure.unit(fold).never_live
    assert as_tenant { OrgUnitActivity.caused_by("request-1").map(&:reload) }.all?(&:changed_back?)
  end

  should "refuse a named date when the same request changed the unit later" do
    request = OrgGraph::StructureCommandHandler.new(actor: @context, cause_id: "request-1")
    fold = SecureRandom.uuid_v7
    as_tenant do
      request.create_unit(fold, "Fold", level_id: @group, parent_id: @payments, effective_on: @today + 2, withdrawn_level_id: @squad)
      request.rename_unit(fold, "Folded", effective_on: @today + 4)
    end
    written = event_store.read.count

    refusal = assert_raises(RuntimeError) { as_tenant { handler.change_back_group("request-1", effective_on: @today + 2) } }

    assert_equal "Name no date: this request also changed things after #{(@today + 2).iso8601}, and each part changes back on its own day",
                 refusal.message
    assert_equal written, event_store.read.count
  end

  should "refuse, in the structure, type changes or a date the creation didn't write" do
    fold = create_fold
    created, retyped = activity(fold)
    loaded = structure

    error = assert_raises(RuntimeError) { loaded.change_held_creation_back(fold, kinds: [], changed_back_id: created.event_id, effective_on: (@today + 2).iso8601) }
    assert_equal "These aren't the type changes Fold's creation wrote", error.message
    error = assert_raises(RuntimeError) do
      loaded.change_held_creation_back(fold, kinds: [ retyped.event_id ], changed_back_id: created.event_id, effective_on: (@today + 3).iso8601)
    end
    assert_equal "A creation held across a withdrawal changes back on its own date, #{(@today + 2).iso8601}", error.message
    error = assert_raises(RuntimeError) { loaded.change_held_creation_back(@hub, kinds: [], changed_back_id: created.event_id, effective_on: (@today + 1).iso8601) }
    assert_equal "Hub wasn't created across a withdrawal", error.message
  end

  should "fold the change back the same way live and replayed, in the structure and every reader's tables" do
    fold = create_fold
    as_tenant { handler.change_back_group(cause_of(fold)) }
    live = structure

    replayed = as_tenant { AggregateRoot::Repository.new(event_store).load(OrgGraph::StructureAggregate.new, EventStreamNaming.org_structure_stream) }
    assert_equal live.unit(fold).to_h, replayed.unit(fold).to_h
    [ OrgGraph::Projections::Structure, OrgGraph::Projections::History, OrgGraph::Projections::UnitActivity ].each do |projection|
      before = snapshot_read_models(projection, @tenant)
      as_tenant { projection.reset!(tenant: @tenant) }
      Projections::Replayer.replay(projection_class: projection, tenant: @tenant)

      assert_equal before, snapshot_read_models(projection, @tenant), projection.name
    end
  end

  private

  def handler = OrgGraph::ChangeBackHandler.new(actor: @context)

  def create_fold(on: @today + 2)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @admin.create_unit(unit_id, "Fold", level_id: @group, parent_id: @payments, effective_on: on, withdrawn_level_id: @squad) }
    unit_id
  end

  def activity(unit_id) = as_tenant { OrgUnitActivity.where(unit_id:).order(:position).to_a }

  def cause_of(unit_id) = activity(unit_id).first.cause_id

  def stood_on(day) = as_tenant { OrgGraph::AsOf.new(context: @context, date: day).call }.units.map(&:id)

  def owner_context(*unit_ids)
    as_tenant do
      person = create(:person, tenant: @tenant)
      OrgGraph::CommandHandler.new(actor: SYSTEM).record_person(person.id, provider: "espalia", effective_on: @today.iso8601,
                                                                           employment_status: "employed")
      unit_ids.each { @system.add_unit_owner(it, person.id, effective_on: @today) }
      tenant_user = create(:tenant_user, tenant: @tenant, role: :member, person:)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person:)
    end
  end

  def event_store = Rails.configuration.event_store

  def structure = as_tenant { OrgGraph::Repository.new.load_structure }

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

  def create_unit(name, level_id, parent_id: nil, on: @today)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: on) }
    unit_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
