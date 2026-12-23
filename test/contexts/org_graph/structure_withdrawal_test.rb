# frozen_string_literal: true

require "test_helper"

class OrgGraph::StructureWithdrawalTest < ActiveSupport::TestCase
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

  def structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)

  def last_id = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream).last.event_id

  def aggregate(fresh: false)
    OrgGraph::StructureCache.clear if fresh
    OrgGraph::Repository.new.load_structure
  end

  def read(aggregate, unit_id)
    { parents: DAYS.map { aggregate.send(:parent_on, unit_id, it) }, kinds: DAYS.map { aggregate.send(:kind_on, unit_id, it) },
      changed_on: aggregate.unit_changed_on(unit_id) }
  end

  def reads(aggregate) = [ @payments, @core, @checkout ].to_h { [ it, read(aggregate, it) ] }

  # Makes the change on 2 March, changes it back on `on` and restores it the same day, then changes it back on its own day.
  def withdraw(changed, was, on:)
    yield changed, "2026-03-02", nil
    original = last_id
    yield was, on, original
    yield changed, on, last_id
    yield was, "2026-03-02", original
  end

  should "withdraw a move restored on a later day, and every change back traced to it" do
    as_tenant do
      before = reads(aggregate)
      withdraw(@core, @payments, on: "2026-03-08") { |to, on, changed_back_id| structure.move_unit(@checkout, to, effective_on: on, changed_back_id:) }

      assert_equal before, reads(aggregate)
      assert_equal before, reads(aggregate(fresh: true))
      structure.retire_unit(@core, effective_on: "2026-03-03")
      assert OrgUnit.find(@core).retired_on
    end
  end

  should "withdraw a type change restored on a later day, and every change back traced to it" do
    as_tenant do
      before = reads(aggregate)
      withdraw(@group, @tribe, on: "2026-03-08") { |to, on, changed_back_id| structure.change_unit_kind(@core, to, effective_on: on, changed_back_id:) }

      assert_equal before, reads(aggregate)
      assert_equal before, reads(aggregate(fresh: true))
    end
  end

  should "keep a change changed back on a later day, as no withdrawal" do
    as_tenant do
      structure.move_unit(@checkout, @core, effective_on: "2026-03-02")
      structure.move_unit(@checkout, @payments, effective_on: "2026-03-08", changed_back_id: last_id)

      assert_equal [ @core, @payments ], [ "2026-03-07", "2026-03-08" ].map { aggregate(fresh: true).send(:parent_on, @checkout, it) }
      assert_equal Date.new(2026, 3, 8), aggregate.unit_changed_on(@core)
    end
  end
end
