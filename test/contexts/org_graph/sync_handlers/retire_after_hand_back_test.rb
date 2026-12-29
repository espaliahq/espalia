# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/rebuild_lock"

# Retiring a unit whose level was handed back while an HRIS still held some of
# its memberships ([#1246](https://github.com/espaliahq/espalia/issues/1246)).
class OrgGraph::SyncHandlers::RetireAfterHandBackTest < ActiveSupport::TestCase
  include RebuildLock

  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    admin_context = as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
    @admin = OrgGraph::StructureCommandHandler.new(actor: admin_context)
    @admin_people = OrgGraph::CommandHandler.new(actor: admin_context)
    @department, @team = Array.new(2) { SecureRandom.uuid_v7 }
    @billing, @payments = Array.new(2) { SecureRandom.uuid_v7 }

    as_tenant do
      @ada = create(:person, tenant: @tenant)
      @system.add_level(@team, "Team", effective_on: "2026-01-01")
      @system.add_level(@department, "Department", effective_on: "2026-01-01")
      @system.create_unit(@billing, "Billing", level_id: @department, effective_on: "2026-01-01")
      @people.record_person(@ada.id, provider: "espalia", effective_on: "2026-01-01", employment_status: "employed")
    end
  end

  should "end the membership the HRIS still holds, as the HRIS, when an admin retires the unit" do
    hand_back_with_held_membership

    as_tenant { @admin.retire_unit(@payments, effective_on: "2026-06-30") }

    ended = person_events.select { |event| event.is_a?(OrgGraph::Events::MembershipEnded) }.sole
    assert_equal [ @payments, "hibob", "2026-06-30" ], ended.data.values_at(:unit_id, :provider, :effective_on)
    as_tenant do
      assert_not OrgMembership.exists?(person_id: @ada.id, unit_id: @payments)
      period = OrgFactPeriod.current.find_by!(subject_id: @ada.id, fact: "membership", key: @payments)
      assert_equal [ "hibob", Date.new(2026, 7, 1) ], [ period.provider, period.effective_to ]
    end
  end

  should "still refuse to end a membership of a live unit as anyone but the unit's provider" do
    hand_back_with_held_membership

    assert_raises(OrgGraph::ProviderRefused) do
      as_tenant { @people.end_membership(@ada.id, @payments, provider: "hibob", effective_on: "2026-06-30") }
    end
  end

  private

  # Hands the level back through the structure command alone, which leaves the
  # HRIS's memberships as they were: the case the handover service's own
  # transfer doesn't reach.
  def hand_back_with_held_membership
    as_tenant do
      @admin.set_level_provider(@team, "hibob", effective_on: "2026-02-01", field: "department")
      @system.create_unit(@payments, "Payments", level_id: @team, provider: "hibob", external_ref: "payments",
                                                 effective_on: "2026-02-01")
      @people.set_membership(@ada.id, @payments, provider: "hibob", allocation: 0.5, role: "Tech lead", effective_on: "2026-02-01")
      @admin.hand_back_level(@team, effective_on: "2026-03-01")
    end
  end

  def as_tenant(&block)
    ActsAsTenant.with_tenant(@tenant, &block)
  end

  def person_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id, tenant: @tenant)).to_a
  end
end
