# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/rebuild_lock"
require_relative "../../../support/stranded_membership"

# Retiring a unit whose level was handed back while an HRIS still held some of
# its memberships ([#1246](https://github.com/espaliahq/espalia/issues/1246)).
class OrgGraph::SyncHandlers::RetireAfterHandBackTest < ActiveSupport::TestCase
  include RebuildLock
  include StrandedMembership

  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @admin_context = as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
    @admin = OrgGraph::StructureCommandHandler.new(actor: @admin_context)
    @admin_people = OrgGraph::CommandHandler.new(actor: @admin_context)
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

  should "place the person in an Espalia successor on the same terms, when the HRIS can't" do
    hand_back_with_held_membership

    as_tenant do
      @admin.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ @billing ],
                                                     effective_on: "2026-06-30", retire_predecessors: true)
    end

    ended, set = person_events.last(2)
    assert_kind_of OrgGraph::Events::MembershipEnded, ended
    assert_equal [ @payments, "hibob", "2026-06-29" ], ended.data.values_at(:unit_id, :provider, :effective_on)
    assert_kind_of OrgGraph::Events::MembershipSet, set
    assert_equal [ @billing, "espalia", 0.5, "Tech lead", "2026-06-30" ],
                 set.data.values_at(:unit_id, :provider, :allocation, :role, :effective_on)
    as_tenant do
      assert_equal [ [ @billing, Date.new(2026, 6, 30) ] ], OrgMembership.where(person_id: @ada.id).pluck(:unit_id, :member_since)
      periods = OrgFactPeriod.current.where(subject_id: @ada.id, fact: "membership").where.not(value: nil).order(:effective_from)
      assert_equal [ [ @payments, Date.new(2026, 2, 1), Date.new(2026, 6, 30) ], [ @billing, Date.new(2026, 6, 30), nil ] ],
                   periods.pluck(:key, :effective_from, :effective_to)
    end
  end

  should "end on the move's own day a membership that last changed then, and place them from the day after" do
    hand_back_with_held_membership do
      @people.set_membership(@ada.id, @payments, provider: "hibob", allocation: 0.8, role: "Tech lead", effective_on: "2026-06-30")
    end
    as_tenant do
      @admin.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ @billing ],
                                                     effective_on: "2026-06-30", retire_predecessors: true)
    end

    ended, set = person_events.last(2)
    assert_equal [ "2026-06-30", "2026-07-01", 0.8 ], [ ended.data[:effective_on], set.data[:effective_on], set.data[:allocation] ]
  end

  should "keep a person's own place in the successor, ending only the HRIS's membership" do
    hand_back_with_held_membership
    as_tenant do
      @people.set_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-02-01")
      @admin.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ @billing ],
                                                     effective_on: "2026-06-30", retire_predecessors: true)
    end

    assert_kind_of OrgGraph::Events::MembershipEnded, person_events.last
    assert_equal "2026-06-30", person_events.last.data[:effective_on]
    as_tenant do
      assert_equal [ [ @billing, Date.new(2026, 2, 1) ] ], OrgMembership.where(person_id: @ada.id).pluck(:unit_id, :member_since)
    end
  end

  should "change the retirement back, making the person a member again as they were" do
    hand_back_with_held_membership
    as_tenant { @admin.retire_unit(@payments, effective_on: "2026-06-30") }
    cause_id = as_tenant { OrgUnitActivity.find_by!(event_id: latest_retirement_id, unit_id: @payments).cause_id }

    assert_nil as_tenant { change_backs.group_refusal(cause_id) }
    as_tenant { change_backs.change_back_group(cause_id) }

    as_tenant do
      assert_not OrgUnit.find(@payments).retired?
      membership = OrgMembership.find_by!(person_id: @ada.id, unit_id: @payments)
      assert_equal [ "hibob", 0.5, "Tech lead", Date.new(2026, 2, 1) ],
                   [ membership.provider, membership.allocation.to_f, membership.role, membership.member_since ]
    end
  end

  should "refuse to change back alone the place a merge gave someone in its successor" do
    hand_back_with_held_membership
    as_tenant do
      @admin.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ @billing ],
                                                     effective_on: "2026-06-30", retire_predecessors: true)
    end

    as_tenant do
      placed = OrgUnitActivity.where(unit_id: @billing, person_id: @ada.id, event_type: "MembershipSet").sole
      assert_equal "Payments was retired through a succession, so it can't come back", change_backs.refusal(placed)
    end
  end

  should "still refuse to change back an end the HRIS wrote itself" do
    grace = as_tenant { create(:person, tenant: @tenant) }
    hand_back_with_held_membership do
      @people.record_person(grace.id, provider: "espalia", effective_on: "2026-01-01", employment_status: "employed")
      @people.set_membership(grace.id, @payments, provider: "hibob", effective_on: "2026-02-01")
      @people.end_membership(grace.id, @payments, provider: "hibob", effective_on: "2026-02-15")
    end

    as_tenant do
      ended = OrgUnitActivity.where(unit_id: @payments, person_id: grace.id, event_type: "MembershipEnded").sole
      assert_equal "HiBob supplies this; change it there", change_backs.refusal(ended)
    end
  end

  should "end, without placing, someone whose membership of the successor ended after the move's day" do
    hand_back_with_held_membership
    as_tenant do
      @people.set_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-02-01")
      @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-05-01")
      @admin.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ @billing ],
                                                     effective_on: "2026-03-31", retire_predecessors: true)
    end

    ended = person_events.last
    assert_kind_of OrgGraph::Events::MembershipEnded, ended
    assert_equal [ @payments, "hibob", "2026-03-31" ], ended.data.values_at(:unit_id, :provider, :effective_on)
    as_tenant { assert_not OrgMembership.exists?(person_id: @ada.id) }
  end

  context "a membership the retirement left open" do
    should "be placed in the successor as Espalia's by the repair sweep, and counted as moved" do
      hand_back_with_held_membership
      strand_into_billing

      assert_equal 1, OrgGraph::StrandedMemberships.new(@tenant).close!.moved

      ended, set = person_events.last(2)
      assert_equal [ @payments, "hibob", "2026-06-29" ], ended.data.values_at(:unit_id, :provider, :effective_on)
      assert_equal [ @billing, "espalia", "2026-06-30" ], set.data.values_at(:unit_id, :provider, :effective_on)
    end

    should "let an admin neither move nor end it as the HRIS" do
      hand_back_with_held_membership
      strand_into_billing

      as_tenant do
        assert_raises(OrgGraph::ProviderRefused) { @admin_people.move_membership(@ada.id, @payments, @billing, effective_on: "2026-07-01") }
        assert_raises(OrgGraph::ProviderRefused) do
          @admin_people.end_membership(@ada.id, @payments, provider: "hibob", effective_on: "2026-07-01")
        end
      end
      assert_kind_of OrgGraph::Events::MembershipSet, person_events.last
    end

    should "change back with its retirement once the sweep has ended it" do
      hand_back_with_held_membership
      without_the_retire_handler { as_tenant { @admin.retire_unit(@payments, effective_on: "2026-06-30") } }
      OrgGraph::StrandedMemberships.new(@tenant).close!
      cause_id = as_tenant { OrgUnitActivity.find_by!(event_id: latest_retirement_id, unit_id: @payments).cause_id }

      assert_nil as_tenant { change_backs.group_refusal(cause_id) }
      as_tenant { change_backs.change_back_group(cause_id) }

      as_tenant do
        assert_not OrgUnit.find(@payments).retired?
        assert_equal [ @payments ], OrgMembership.where(person_id: @ada.id).pluck(:unit_id)
      end
    end

    should "be counted as ended when the sweep can't place the person in the successor" do
      hand_back_with_held_membership do
        @people.set_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-02-01")
        @people.end_membership(@ada.id, @billing, provider: "espalia", effective_on: "2026-08-01")
      end
      strand_into_billing

      outcome = OrgGraph::StrandedMemberships.new(@tenant).close!

      assert_equal [ 1, 0, 0 ], [ outcome.ended, outcome.moved, outcome.failed ]
      assert_equal [ @payments, "2026-06-30" ], person_events.last.data.values_at(:unit_id, :effective_on)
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
  def hand_back_with_held_membership(&before_hand_back)
    as_tenant do
      @admin.set_level_provider(@team, "hibob", effective_on: "2026-02-01", field: "department")
      @system.create_unit(@payments, "Payments", level_id: @team, provider: "hibob", external_ref: "payments",
                                                 effective_on: "2026-02-01")
      @people.set_membership(@ada.id, @payments, provider: "hibob", allocation: 0.5, role: "Tech lead", effective_on: "2026-02-01")
      before_hand_back&.call
      @admin.hand_back_level(@team, effective_on: "2026-03-01")
    end
  end

  def strand_into_billing
    without_the_retire_handler do
      as_tenant do
        @admin.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ @billing ],
                                                       effective_on: "2026-06-30", retire_predecessors: true)
      end
    end
  end

  def change_backs = OrgGraph::ChangeBackHandler.new(actor: @admin_context)

  def latest_retirement_id
    Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))
         .of_type([ OrgGraph::Events::UnitRetired ]).last.event_id
  end

  def as_tenant(&block)
    ActsAsTenant.with_tenant(@tenant, &block)
  end

  def person_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id, tenant: @tenant)).to_a
  end
end
