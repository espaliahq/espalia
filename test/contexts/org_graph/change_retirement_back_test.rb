# frozen_string_literal: true

require "test_helper"

# Changing back a unit's retirement, in the structure itself: the unit and any
# structure it gave up come back from the retirement's date
# ([#496](https://github.com/espaliahq/espalia/issues/496)).
class OrgGraph::ChangeRetirementBackTest < ActiveSupport::TestCase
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
    @department, @tribe, @squad, @pod, @group = Array.new(5) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.add_level(@department, "Department", effective_on: @start)
      @system.add_level(@tribe, "Tribe", effective_on: @start)
      @system.add_level(@squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: @start)
      @system.add_level(@pod, "Pod", parent_ids: [ @squad ], top: false, effective_on: @start)
    end
    @payments = create_unit("Payments", @tribe)
    @checkout = create_unit("Checkout", @squad, parent_id: @payments)
  end

  should "bring the unit back beneath the same parent, with the same type and owners, from its retirement date" do
    owner = as_tenant { create(:person, tenant: @tenant) }
    as_tenant { @system.add_unit_owner(@checkout, owner.id, effective_on: @start) }
    retirement_id = retire(@checkout)

    reinstated = change_back(@checkout, retirement_id)

    unit = reinstated.unit(@checkout)
    assert_not unit.retired
    assert_nil unit.retired_on
    assert_equal [ @payments, @squad, Set[owner.id] ], [ unit.parent_id, unit.level_id, unit.owner_ids ]
    event = reinstated.unpublished_events.to_a.last
    assert_instance_of OrgGraph::Events::UnitReinstated, event
    assert_equal({ unit_id: @checkout, provider: "espalia", effective_on: @retired_on.iso8601, reinstated_by_id: nil,
                   changed_back_id: retirement_id }, event.data)
  end

  should "declare the structure the retirement withdrew again, with the same type ids" do
    as_tenant do
      @admin.declare_structure(@checkout, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                           conversion: {}, effective_on: @start)
    end
    retirement_id = retire(@checkout)
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last

    reinstated = change_back(@checkout, retirement_id, levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id)

    assert_equal [ @group ], reinstated.declared_structures.fetch(@checkout).kinds.map(&:id)
    assert_equal withdrawal.event_id, reinstated.unpublished_events.to_a.last.data[:changed_back_id]
  end

  should "show the unit live again in the structure, its history and its activity" do
    retirement_id = retire(@checkout)
    reinstate(@checkout, retirement_id)

    as_tenant do
      assert_nil OrgUnit.find(@checkout).retired_on
      statuses = OrgFactPeriod.current.where(subject_id: @checkout, fact: "status").pluck(:effective_from, :effective_to, :value)
      assert_equal [ [ @start, nil, { "status" => "live" } ] ], statuses
      entry = OrgUnitActivity.find_by!(unit_id: @checkout, event_type: "UnitReinstated")
      assert_equal [ retirement_id, { "reinstated" => true } ], [ entry.changes_back_id, entry.after ]
      assert_equal entry.event_id, OrgUnitActivity.find_by!(event_id: retirement_id).changed_back_by_id
      assert_equal "Brought the unit back", OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context).items.first.parts.first.description
    end
  end

  should "refuse a unit that isn't retired, or a retirement that isn't its latest" do
    retirement_id = retire(@checkout)
    reinstate(@checkout, retirement_id)

    assert_refused("Checkout isn't retired") { change_back(@checkout, retirement_id) }
    as_tenant { @system.retire_unit(@checkout, effective_on: @retired_on) }
    assert_refused("This isn't Checkout's latest retirement") { change_back(@checkout, retirement_id) }
  end

  should "refuse a retirement through a succession" do
    basket = create_unit("Basket", @squad, parent_id: @payments)
    as_tenant do
      @system.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @checkout ], successor_ids: [ basket ],
                                                      effective_on: @retired_on, retire_predecessors: true)
    end

    assert_refused("Checkout was retired through a succession, so it can't come back") do
      change_back(@checkout, latest_retirement_id)
    end
  end

  should "refuse a unit an HRIS supplies" do
    as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @start, field: "department") }
    engineering = SecureRandom.uuid_v7
    as_tenant do
      @system.create_unit(engineering, "Engineering", level_id: @department, provider: "hibob", external_ref: "dept-7", effective_on: @start)
      @system.retire_unit(engineering, provider: "hibob", effective_on: @retired_on)
    end

    assert_refused("#{HrisConfig.provider_label('hibob')} supplies Engineering; change it there") do
      change_back(engineering, latest_retirement_id)
    end
  end

  should "refuse while its parent is retired too, until that comes back first" do
    retirement_id = retire(@checkout)
    parent_retirement_id = retire(@payments, on: @today)

    assert_refused("Payments is retired too, so change its retirement back first") { change_back(@checkout, retirement_id) }
    reinstate(@payments, parent_retirement_id, on: @today)
    assert_not change_back(@checkout, retirement_id).unit(@checkout).retired
  end

  should "refuse a type that may no longer sit beneath its parent" do
    retirement_id = retire(@checkout)
    as_tenant { @system.set_kind_parents(@squad, parent_ids: [], top: true, effective_on: @today) }

    assert_refused(/Squad can't sit under Tribe/) { change_back(@checkout, retirement_id) }
  end

  should "refuse a type removed since" do
    retirement_id = retire(@checkout)
    as_tenant { @system.remove_level(@pod, effective_on: @today) }
    as_tenant { @system.remove_level(@squad, effective_on: @today) }

    assert_refused(/isn't a unit type of the organisation's structure/) { change_back(@checkout, retirement_id) }
  end

  should "refuse any date but the retirement's own" do
    retirement_id = retire(@checkout)

    assert_refused("A retirement changes back on its own date, #{@retired_on.iso8601}") do
      change_back(@checkout, retirement_id, on: @today)
    end
  end

  private

  def retire(unit_id, on: @retired_on)
    as_tenant { @system.retire_unit(unit_id, effective_on: on) }
    latest_retirement_id
  end

  def latest_retirement_id = structure_events.of_type([ OrgGraph::Events::UnitRetired ]).last.event_id

  def structure_events = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))

  # Changes it back on an aggregate loaded for the test, without storing it.
  def change_back(unit_id, retirement_id, on: @retired_on, **structure)
    as_tenant do
      aggregate = OrgGraph::Repository.new.load_structure
      aggregate.change_retirement_back(unit_id, changed_back_id: retirement_id, effective_on: on, **structure)
      aggregate
    end
  end

  def reinstate(unit_id, retirement_id, on: @retired_on)
    as_tenant do
      OrgGraph::Repository.new.with_structure do |structure|
        structure.change_retirement_back(unit_id, changed_back_id: retirement_id, effective_on: on)
      end
    end
  end

  def assert_refused(message, &)
    error = assert_raises(RuntimeError, &)
    message.is_a?(Regexp) ? assert_match(message, error.message) : assert_equal(message, error.message)
  end

  def create_unit(name, level_id, parent_id: nil)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: @start) }
    unit_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
