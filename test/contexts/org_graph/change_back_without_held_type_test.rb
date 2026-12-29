# frozen_string_literal: true

require "test_helper"

# Changing back a retirement whose structure lost a type to another structure
# after the withdrawal ([#1132](https://github.com/espaliahq/espalia/issues/1132)).
class OrgGraph::ChangeBackWithoutHeldTypeTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @admin_context = as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
    @admin = OrgGraph::StructureCommandHandler.new(actor: @admin_context)
    @today = Date.current
    @start = @today - 10
    @retired_on = @today - 2
    @tribe, @squad, @group = Array.new(3) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.add_level(@tribe, "Tribe", effective_on: @start)
      @system.add_level(@squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: @start)
    end
    @payments = create_unit("Payments", @tribe)
    @checkout = create_unit("Checkout", @squad, parent_id: @payments)
    @hub = create_unit("Hub", @tribe)
  end

  should "refuse before the unit comes back, leaving the aggregate as it found it" do
    retirement_id, withdrawal = retire_after_hub_held_group

    aggregate = as_tenant { OrgGraph::Repository.new.load_structure }
    error = assert_raises(RuntimeError) do
      as_tenant do
        aggregate.change_retirement_back(@checkout, changed_back_id: retirement_id, effective_on: @retired_on,
                                                    levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id)
      end
    end

    assert_match(/\AGroup was a type of Hub's structure after Checkout's structure was withdrawn/, error.message)
    assert_empty aggregate.unpublished_events.to_a
    assert aggregate.unit(@checkout).retired
  end

  private

  # Checkout's structure holds Group; Checkout retires, withdrawing it, and
  # Hub's structure holds Group for a day before letting it go.
  def retire_after_hub_held_group
    declare_structure(@checkout, @group)
    declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
    as_tenant { @system.retire_unit(@checkout, effective_on: @retired_on) }
    retirement = structure_events.of_type([ OrgGraph::Events::UnitRetired ]).last
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    as_tenant do
      @admin.add_level(@group, "Group", effective_on: @retired_on + 1, structure_unit_id: @hub)
      @admin.remove_level(@group, effective_on: @today, structure_unit_id: @hub)
    end
    [ retirement.event_id, withdrawal ]
  end

  def declare_structure(unit_id, level_id, name: "Group")
    as_tenant do
      @admin.declare_structure(unit_id, levels: [ { level_id:, name:, parent_level_ids: [], top: true } ],
                                        conversion: {}, effective_on: @start)
    end
  end

  def structure_events = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))

  def create_unit(name, level_id, parent_id: nil)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: @start) }
    unit_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
