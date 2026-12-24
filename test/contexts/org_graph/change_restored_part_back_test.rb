# frozen_string_literal: true

require "test_helper"

class OrgGraph::ChangeRestoredPartBackTest < ActiveSupport::TestCase
  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    travel_to Time.zone.parse("2026-03-10 09:00")
    @tribe, @squad, @group = Array.new(3) { SecureRandom.uuid_v7 }
    @payments, @core, @checkout = Array.new(3) { SecureRandom.uuid_v7 }
    as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      @admin = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
      system = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
      system.add_level(@tribe, "Tribe", effective_on: "2026-03-01")
      system.add_level(@group, "Group", effective_on: "2026-03-01")
      system.add_level(@squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: "2026-03-01")
      system.create_unit(@payments, "Payments", level_id: @tribe, effective_on: "2026-03-01")
      system.create_unit(@core, "Core", level_id: @tribe, effective_on: "2026-03-01")
      system.create_unit(@checkout, "Checkout", level_id: @squad, parent_id: @payments, effective_on: "2026-03-01")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def request = OrgGraph::StructureCommandHandler.new(actor: @admin, cause_id: "plan-apply")

  def handler = OrgGraph::ChangeBackHandler.new(actor: @admin)

  # Changes the request's one change back alone, then that change back, both on the same later day.
  def restore_on(day)
    part = OrgUnitActivity.caused_by("plan-apply").sole
    handler.change_back(part, effective_on: day)
    handler.change_back(OrgUnitActivity.find_by!(changes_back_id: part.event_id), effective_on: day)
  end

  def unit(id) = OrgUnit.find(id)

  def written = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream).to_a.size

  should "change back a request whose move was restored on a day after its own, withdrawing the restoration" do
    as_tenant do
      request.move_unit(@checkout, @core, effective_on: "2026-03-02")
      restore_on("2026-03-08")

      assert_nil handler.group_refusal("plan-apply")
      handler.change_back_group("plan-apply")
      structure = OrgGraph::Repository.new.load_structure
      assert_equal [ @payments, @payments ], %w[2026-03-02 2026-03-09].map { structure.send(:parent_on, @checkout, it) }
    end
  end

  should "refuse a request's change back named before its move's restoration, and take it on that day" do
    as_tenant do
      request.move_unit(@checkout, @core, effective_on: "2026-03-02")
      restore_on("2026-03-08")
      before = written
      reason = "A change to Checkout was changed back and restored on 2026-03-08, after the day this would " \
               "change it back on, so change this back on that day or later, or with no day named"

      assert_raises(RuntimeError, match: reason) { handler.change_back_group("plan-apply", effective_on: "2026-03-05") }
      assert_equal before, written

      handler.change_back_group("plan-apply", effective_on: "2026-03-08")
      assert_equal @payments, unit(@checkout).parent_id
    end
  end

  should "take a request's change back named on its move's own day, as with no day named" do
    as_tenant do
      request.move_unit(@checkout, @core, effective_on: "2026-03-02")
      restore_on("2026-03-08")

      handler.change_back_group("plan-apply", effective_on: "2026-03-02")
      structure = OrgGraph::Repository.new.load_structure
      assert_equal [ @payments, @payments ], %w[2026-03-02 2026-03-09].map { structure.send(:parent_on, @checkout, it) }
    end
  end

  should "change back a request whose type change was restored on a day after its own" do
    as_tenant do
      was = unit(@core).level_id
      request.change_unit_kind(@core, @group, effective_on: "2026-03-02")
      restore_on("2026-03-08")

      assert_nil handler.group_refusal("plan-apply")
      handler.change_back_group("plan-apply")
      assert_equal was, OrgGraph::Repository.new.load_structure.send(:kind_on, @core, "2026-03-09")
    end
  end
end
