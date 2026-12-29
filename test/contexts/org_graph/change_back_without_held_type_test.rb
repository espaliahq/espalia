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

  should "bring the unit back with its owners and a structure without the held type, leaving History's rows for it alone" do
    owner = as_tenant { create(:person, tenant: @tenant) }
    as_tenant { @system.add_unit_owner(@checkout, owner.id, effective_on: @start) }
    retirement_id, withdrawal = retire_after_hub_held_group(also: team_level)
    history = group_in_history
    assert_equal [ @checkout, @hub ], history.map { it[1]&.fetch("structure_unit_id") }.compact.uniq

    aggregate = change_back(retirement_id, withdrawal, { @group => :leave_out }, store: true)

    unit = aggregate.unit(@checkout)
    assert_not unit.retired
    assert_equal [ @payments, @squad, Set[owner.id] ], [ unit.parent_id, unit.level_id, unit.owner_ids ]
    assert_equal [ [ @team, "Team" ] ], aggregate.declared_structures.fetch(@checkout).kinds.map { [ it.id, it.name ] }
    assert_equal history, group_in_history
  end

  should "bring the held type back under a new id, with the same name, and the types beneath it following" do
    retirement_id, withdrawal = retire_after_hub_held_group(also: team_level(parent_level_ids: [ @group ], top: false))
    history = group_in_history
    assert_equal [ @checkout, @hub ], history.map { it[1]&.fetch("structure_unit_id") }.compact.uniq

    aggregate = change_back(retirement_id, withdrawal, { @group.to_s => "new_id" }, store: true)

    group, team = aggregate.declared_structures.fetch(@checkout).kinds
    assert_not_equal @group, group.id
    assert_equal [ "Group", "Team" ], [ group.name, team.name ]
    assert_equal [ group.id ], team.parent_ids
    assert_equal history, group_in_history
  end

  should "refuse to leave out the structure's only type" do
    retirement_id, withdrawal = retire_after_hub_held_group

    assert_refused("Group is Checkout's structure's only type, so bring it back under a new id instead") do
      change_back(retirement_id, withdrawal, { @group => :leave_out })
    end
  end

  should "refuse to leave out a type another type sits only beneath" do
    retirement_id, withdrawal = retire_after_hub_held_group(also: team_level(parent_level_ids: [ @group ], top: false))

    assert_refused("Team sits only beneath Group, so bring Group back under a new id instead") do
      change_back(retirement_id, withdrawal, { @group => :leave_out })
    end
  end

  should "refuse a choice for a type no other structure held, or one the structure doesn't hold" do
    retirement_id, withdrawal = retire_after_hub_held_group(also: team_level)

    assert_refused("No other structure has held Team, so it comes back as it was") do
      change_back(retirement_id, withdrawal, { @group => :leave_out, @team => :new_id })
    end
    assert_raises(ArgumentError) { change_back(retirement_id, withdrawal, { SecureRandom.uuid_v7 => :leave_out }) }
    assert_raises(ArgumentError) { change_back(retirement_id, withdrawal, { @group => :rename }) }
  end

  should "refuse either choice while a unit coming back in the same change holds the type, and say what to do instead" do
    basket = SecureRandom.uuid_v7
    retirement_id, withdrawal = retire_after_hub_held_group(also: team_level) do
      as_tenant do
        @system.create_unit(basket, "Basket", level_id: @group, parent_id: @checkout, effective_on: @start)
        @system.retire_unit(basket, effective_on: @retired_on)
      end
    end

    %i[leave_out new_id].each do |choice|
      assert_refused("Basket comes back in the same change and is a Group, so Checkout's structure can't come back " \
                     "without Group. Change Basket's retirement back on its own first, or choose the other way") do
        change_back(retirement_id, withdrawal, { @group => choice }, returning: [ basket ])
      end
    end
  end

  private

  # The unit's structure holds Group; the unit retires, withdrawing it, and
  # Hub's structure holds Group for a day before letting it go.
  def retire_after_hub_held_group(also: nil)
    declare_structure(@checkout, @group, also:)
    declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
    yield if block_given?
    as_tenant { @system.retire_unit(@checkout, effective_on: @retired_on) }
    retirement = structure_events.of_type([ OrgGraph::Events::UnitRetired ]).last
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    as_tenant do
      @admin.add_level(@group, "Group", effective_on: @retired_on + 1, structure_unit_id: @hub)
      @admin.remove_level(@group, effective_on: @today, structure_unit_id: @hub)
    end
    [ retirement.event_id, withdrawal ]
  end

  def declare_structure(unit_id, level_id, name: "Group", also: nil)
    as_tenant do
      @admin.declare_structure(unit_id, levels: [ { level_id:, name:, parent_level_ids: [], top: true }, also ].compact,
                                        conversion: {}, effective_on: @start)
    end
  end

  def team_level(parent_level_ids: [], top: true)
    @team ||= SecureRandom.uuid_v7
    { level_id: @team, name: "Team", parent_level_ids:, top: }
  end

  # Changes it back on an aggregate loaded for the test; stored, it returns the structure as reloaded.
  def change_back(retirement_id, withdrawal, held_kinds = {}, returning: [], store: false)
    options = { changed_back_id: retirement_id, effective_on: @retired_on, returning:, held_kinds:,
                levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id }
    as_tenant do
      repository = OrgGraph::Repository.new
      next repository.load_structure.tap { it.change_retirement_back(@checkout, **options) } unless store

      repository.with_structure { it.change_retirement_back(@checkout, **options) }
      repository.load_structure
    end
  end

  def group_in_history
    as_tenant do
      OrgFactPeriod.where(subject_type: "level", fact: "kind", subject_id: @group).order(:effective_from)
                   .pluck(:effective_from, :value, :event_id)
    end
  end

  def assert_refused(message, &)
    assert_equal message, assert_raises(RuntimeError, &).message
  end

  def structure_events = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))

  def create_unit(name, level_id, parent_id: nil)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: @start) }
    unit_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
