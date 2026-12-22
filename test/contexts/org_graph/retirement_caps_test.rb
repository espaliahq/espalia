# frozen_string_literal: true

require "test_helper"

class OrgGraph::RetirementCapsTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant)
    @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @team_level = SecureRandom.uuid_v7
    @payments, @billing = Array.new(2) { SecureRandom.uuid_v7 }

    as_tenant do
      @ada, @grace = create_list(:person, 2, tenant: @tenant)
      @structure.define_taxonomy([ { level_id: @team_level, name: "Team" } ], effective_on: "2026-01-01")
      @structure.create_unit(@payments, "Payments", level_id: @team_level, effective_on: "2026-01-01")
      @structure.create_unit(@billing, "Billing", level_id: @team_level, effective_on: "2026-01-01")
      [ @ada, @grace ].each { |person| @people.record_person(person.id, **ESPALIA, employment_status: "employed") }
      @people.set_membership(@ada.id, @payments, allocation: 0.6, **ESPALIA)
      @people.set_membership(@ada.id, @billing, allocation: 0.4, **ESPALIA)
      @people.set_membership(@grace.id, @billing, **ESPALIA)
      @admin = admin
    end
  end

  context "a leaving corrected past a retirement" do
    setup do
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-06-30")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
      end
    end

    should "cap the end at the retirement, naming it and the date the leaving asked for" do
      cap = ada_moves.last

      assert_equal [ @billing, "2026-07-10" ], cap.data.values_at(:unit_id, :effective_on)
      assert_equal [ retirement.event_id, "2026-07-15" ], cap.data.values_at(:capped_by_id, :uncapped_on)
    end

    should "lift the end to the corrected leaving date once the retirement is changed back" do
      change_back_retirement

      assert as_tenant { OrgUnit.find(@billing).retired_on.nil? }
      assert_equal "2026-07-15", billing_end
    end

    should "lift to the newest leaving date after a second correction while the unit is retired" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-20") }
      change_back_retirement

      assert_equal "2026-07-20", billing_end
    end

    should "lift no further than a leaving corrected back below the uncapped date" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-12") }
      change_back_retirement

      assert_equal "2026-07-12", billing_end
    end
    should "rewrite the cap with a second correction, offering no change back of its own" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-20") }
      rewrite = ada_moves.last

      assert_equal [ "2026-07-10", "2026-07-10", "2026-07-20" ], rewrite.data.values_at(:effective_on, :was_on, :uncapped_on)
      row = as_tenant { OrgUnitActivity.find_by!(event_id: rewrite.event_id) }
      assert_not row.reversible?
      assert_not_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin).refusal(row) }
    end

    should "leave an end moved since the cap where it is, and still change the retirement back" do
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-05") }
      change_back_retirement

      assert as_tenant { OrgUnit.find(@billing).retired_on.nil? }
      assert_equal "2026-07-05", billing_end
    end

    should "refuse to change back the change back, by name, leaving the lifted end" do
      change_back_retirement
      reinstated = structure_events.grep(OrgGraph::Events::UnitReinstated).last
      cause_id = as_tenant { OrgUnitActivity.find_by!(event_id: reinstated.event_id).cause_id }
      handler = OrgGraph::ChangeBackHandler.new(actor: @admin)

      assert_equal "Bringing Billing back can't be changed back", as_tenant { handler.group_refusal(cause_id) }
      assert_raises(RuntimeError, match: /Bringing Billing back can't be changed back/) do
        as_tenant { handler.change_back_group(cause_id) }
      end
      assert_equal "2026-07-15", billing_end
    end
  end

  context "a membership ending after a retirement backdated before it" do
    setup do
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: "2026-07-15")
        @structure.retire_unit(@billing, effective_on: "2026-07-10")
      end
    end

    should "cap the end at the retirement, caused by it" do
      cap = ada_moves.sole

      assert_equal [ @billing, "2026-07-10", "2026-07-15" ], cap.data.values_at(:unit_id, :effective_on, :was_on)
      assert_equal [ retirement.event_id, "2026-07-15" ], cap.data.values_at(:capped_by_id, :uncapped_on)
      assert_equal retirement.event_id, cap.metadata[:causation_id]
    end

    should "leave a membership that ended before the retirement alone" do
      assert_empty person_events(@grace).grep(OrgGraph::Events::MembershipEndMoved)
    end

    should "lift the end back once the retirement is changed back" do
      change_back_retirement

      assert_equal "2026-07-15", billing_end
    end
  end

  private

  def as_tenant(&block)
    ActsAsTenant.with_tenant(@tenant, &block)
  end

  def admin
    tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
    AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
  end

  def retirement = structure_events.grep(OrgGraph::Events::UnitRetired).last

  def change_back_retirement
    cause_id = as_tenant { OrgUnitActivity.find_by!(event_id: retirement.event_id, unit_id: @billing).cause_id }
    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin).change_back_group(cause_id) }
  end

  def ada_moves = person_events(@ada).grep(OrgGraph::Events::MembershipEndMoved)

  def billing_end
    person_events(@ada).select { it.data[:unit_id] == @billing }
                       .select { [ OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipEndMoved ].include?(it.class) }
                       .last&.data&.dig(:effective_on)
  end

  def person_events(person)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id, tenant: @tenant)).to_a
  end

  def structure_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant)).to_a
  end
end
