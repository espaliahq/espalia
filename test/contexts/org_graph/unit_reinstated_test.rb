# frozen_string_literal: true

require "test_helper"

# A unit brought back from retirement reads as live again in the structure,
# its history and its activity. Nothing writes the event yet
# ([#496](https://github.com/espaliahq/espalia/issues/496)), so the test
# publishes it as a change back will.
class OrgGraph::UnitReinstatedTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @admin_context = as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
    @start = Date.current - 10
    @retired_on = Date.current - 2
    @tribe = SecureRandom.uuid_v7
    @payments = SecureRandom.uuid_v7
    as_tenant do
      @system.add_level(@tribe, "Tribe", effective_on: @start)
      @system.create_unit(@payments, "Payments", level_id: @tribe, effective_on: @start)
      @system.retire_unit(@payments, effective_on: @retired_on)
    end
    @retirement_id = structure_events.of_type([ OrgGraph::Events::UnitRetired ]).last.event_id
  end

  should "hold the unit live again in the structure" do
    reinstate

    unit = as_tenant { OrgGraph::Repository.new.load_structure.unit(@payments) }
    assert_not unit.retired
    assert_nil unit.retired_on
    assert_nil as_tenant { OrgUnit.find(@payments).retired_on }
  end

  should "read as never retired in its history" do
    reinstate

    statuses = as_tenant { OrgFactPeriod.current.where(subject_id: @payments, fact: "status").pluck(:effective_from, :effective_to, :value) }
    assert_equal [ [ @start, nil, { "status" => "live" } ] ], statuses
  end

  should "say in its activity that the unit came back" do
    reinstate

    as_tenant do
      entry = OrgUnitActivity.find_by!(unit_id: @payments, event_type: "UnitReinstated")
      assert_equal [ @retirement_id, { "reinstated" => true } ], [ entry.changes_back_id, entry.after ]
      assert_equal "Brought the unit back",
                   OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@payments), actor: @admin_context).items.first.parts.first.description
    end
  end

  private

  def reinstate
    as_tenant do
      Rails.configuration.event_store.publish(
        OrgGraph::Events::UnitReinstated.new(data: { unit_id: @payments, provider: "espalia", effective_on: @retired_on.iso8601,
                                                     reinstated_by_id: nil, changed_back_id: @retirement_id },
                                             metadata: { tenant_id: @tenant.id }),
        stream_name: EventStreamNaming.org_structure_stream
      )
    end
  end

  def structure_events = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
