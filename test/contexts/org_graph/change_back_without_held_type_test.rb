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

  context "with the held type still Hub's" do
    should "offer the choice, then bring the type back under a new id while Hub keeps it" do
      retirement_id, withdrawal = retire_after_hub_held_group(also: team_level, still_held: true)

      assert_refused("Group was a type of Hub's structure after Checkout's structure was withdrawn. " \
                     "Change it back without Group, or with Group under a new id") { change_back(retirement_id, withdrawal, {}) }

      aggregate = change_back(retirement_id, withdrawal, { @group => :new_id }, store: true)

      group = aggregate.declared_structures.fetch(@checkout).kinds.find { it.name == "Group" }
      assert_not_equal @group, group.id
      assert aggregate.declared_structures.fetch(@hub).kind(@group)
    end

    should "bring the structure back without the type Hub keeps" do
      retirement_id, withdrawal = retire_after_hub_held_group(also: team_level, still_held: true)

      aggregate = change_back(retirement_id, withdrawal, { @group => :leave_out }, store: true)

      assert_equal [ "Team" ], aggregate.declared_structures.fetch(@checkout).kinds.map(&:name)
    end
  end

  should "refuse to leave out a type when the types left could sit only beneath each other" do
    @lane, @bay = Array.new(2) { SecureRandom.uuid_v7 }
    retirement_id, withdrawal = retire_after_hub_held_group(also: [ { level_id: @lane, name: "Lane", parent_level_ids: [ @group, @bay ], top: false },
                                                                   { level_id: @bay, name: "Bay", parent_level_ids: [ @lane ], top: false } ])

    assert_refused("Lane would have nowhere to sit without Group, so bring Group back under a new id instead") do
      change_back(retirement_id, withdrawal, { @group => :leave_out })
    end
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

  context "with a unit of the held type coming back in the same change" do
    setup do
      @basket = SecureRandom.uuid_v7
      @retirement_id, @withdrawal = retire_after_hub_held_group(also: team_level) do
        as_tenant do
          @system.create_unit(@basket, "Basket", level_id: @group, parent_id: @checkout, effective_on: @start)
          @system.retire_unit(@basket, effective_on: @retired_on)
        end
      end
    end

    should "bring that unit back under the new id" do
      structure = change_back(@retirement_id, @withdrawal, { @group => :new_id }, returning: [ @basket ])
      basket_retirement = structure_events.of_type([ OrgGraph::Events::UnitRetired ]).to_a.find { it.data[:unit_id] == @basket }
      structure.change_retirement_back(@basket, changed_back_id: basket_retirement.event_id, effective_on: @retired_on)

      renamed = structure.declared_structures.fetch(@checkout).kinds.find { it.name == "Group" }
      assert_not_equal @group, renamed.id
      assert_equal renamed.id, structure.unit(@basket).level_id
    end

    should "refuse to leave the type out, saying to give it a new id" do
      assert_refused("Basket comes back in the same change and is a Group, so bring Group back under a new id instead") do
        change_back(@retirement_id, @withdrawal, { @group => :leave_out }, returning: [ @basket ])
      end
    end
  end

  context "with a unit of the held type retired before its parent" do
    setup do
      @basket = SecureRandom.uuid_v7
      declare_structure(@checkout, @group, also: team_level)
      declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
      as_tenant do
        @system.create_unit(@basket, "Basket", level_id: @group, parent_id: @checkout, effective_on: @start)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "earlier").retire_unit(@basket, effective_on: @retired_on - 3)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply").retire_unit(@checkout, effective_on: @retired_on)
        @admin.add_level(@group, "Group", effective_on: @retired_on + 1, structure_unit_id: @hub)
        @admin.remove_level(@group, effective_on: @today, structure_unit_id: @hub)
        OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply", held_kinds: { @group => :new_id })
      end
    end

    should "bring it back later, under the new id from the day that id began" do
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("earlier") }

      renamed = as_tenant { OrgTaxonomyLevel.find_by!(structure_unit_id: @checkout, name: "Group").id }
      assert_equal renamed, as_tenant { OrgUnit.find(@basket).level_id }
      assert_equal [ [ @start, @retired_on, @group ], [ @retired_on, nil, renamed ] ], basket_kinds
    end
  end

  should "bring back a unit with its own structure, retired before its parent, under the new id" do
    @basket = SecureRandom.uuid_v7
    declare_structure(@checkout, @group, also: team_level)
    declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
    as_tenant do
      @system.create_unit(@basket, "Basket", level_id: @group, parent_id: @checkout, effective_on: @start)
    end
    declare_structure(@basket, SecureRandom.uuid_v7, name: "Lane")
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "earlier").retire_unit(@basket, effective_on: @retired_on - 3)
      OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply").retire_unit(@checkout, effective_on: @retired_on)
      @admin.add_level(@group, "Group", effective_on: @retired_on + 1, structure_unit_id: @hub)
      @admin.remove_level(@group, effective_on: @today, structure_unit_id: @hub)
      OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply", held_kinds: { @group => :new_id })
      OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("earlier")
    end
    renamed = as_tenant { OrgTaxonomyLevel.find_by!(structure_unit_id: @checkout, name: "Group").id }
    assert_equal renamed, as_tenant { OrgUnit.find(@basket).level_id }
    assert_equal [ "Lane" ], as_tenant { OrgGraph::Repository.new.load_structure.declared_structures.fetch(@basket).kinds.map(&:name) }
  end

  should "offer the choice for a held type whose name runs over two lines" do
    declare_structure(@checkout, @group, name: "Group\nLane", also: team_level)
    declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply").retire_unit(@checkout, effective_on: @retired_on)
      @admin.add_level(@group, "Group\nLane", effective_on: @retired_on + 1, structure_unit_id: @hub)
      @admin.remove_level(@group, effective_on: @today, structure_unit_id: @hub)
    end

    item = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context).items.find { it.group.cause_id == "plan-apply" } }

    assert_equal({ @group => "Group\nLane" }, item.held_types)
    assert_empty item.kept_types
  end

  context "with a unit of the held type retired before its parent came back under a new id twice" do
    setup do
      @basket = SecureRandom.uuid_v7
      declare_structure(@checkout, @group, also: team_level)
      declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
      as_tenant do
        @system.create_unit(@basket, "Basket", level_id: @group, parent_id: @checkout, effective_on: @start)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "earlier").retire_unit(@basket, effective_on: @start + 2)
        @first = held_then_changed_back(@group, "first", retired_on: @start + 4)
        @second = held_then_changed_back(@first, "second", retired_on: @start + 7)
      end
    end

    should "bring it back under the id its structure holds now, from the day that id began" do
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("earlier") }

      assert_not_equal @first, @second
      assert_equal @second, as_tenant { OrgUnit.find(@basket).level_id }
      assert_equal [ [ @start, @start + 4, @group ], [ @start + 4, @start + 7, @first ], [ @start + 7, nil, @second ] ], basket_kinds
    end
  end

  context "from the unit's activity, with a unit of the held type retired in the same change" do
    setup do
      @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      @ada, @bo = as_tenant { create_list(:person, 2, tenant: @tenant) }
      @basket = SecureRandom.uuid_v7
      declare_structure(@checkout, @group, also: team_level)
      declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
      as_tenant do
        @people.record_person(@ada.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed")
        @people.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 1.0)
        @people.record_person(@bo.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed")
        @people.set_membership(@bo.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 1.0)
        @people.leave(@bo.id, provider: "espalia", effective_on: (@today + 5).iso8601)
        @system.create_unit(@basket, "Basket", level_id: @group, parent_id: @checkout, effective_on: @start)
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(@basket, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
        @admin.add_level(@group, "Group", effective_on: @retired_on + 1, structure_unit_id: @hub)
        @admin.remove_level(@group, effective_on: @today, structure_unit_id: @hub)
      end
    end

    should "bring both units and the member back, with that unit's History under the new id only from its return" do
      assert_equal [ [ @start, nil, @group ] ], basket_kinds
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply", held_kinds: { @group => :new_id }) }

      renamed = as_tenant { OrgTaxonomyLevel.find_by!(structure_unit_id: @checkout, name: "Group").id }
      assert_not_equal @group, renamed
      assert_equal [ @ada.id ], as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id) }
      assert_equal renamed, as_tenant { OrgUnit.find(@basket).level_id }
      assert_equal [ [ @start, @retired_on, @group ], [ @retired_on, nil, renamed ] ], basket_kinds
    end

    should "name the held type the whole change takes a choice for, as one only a new id brings back, as a unit of it returns too" do
      assert_equal [ { @group => "Group" }, nil, [ @group ] ],
                   as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).held_choice("plan-apply") }
    end

    should "count the units and the last days the chosen change back would keep, as the write does" do
      as_tenant { @people.leave(@bo.id, provider: "espalia", effective_on: (@retired_on - 1).iso8601) }
      item = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context).items.find { it.group.cause_id == "plan-apply" } }
      kept = as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply", held_kinds: { @group => :new_id }) }

      assert_equal({ @group => "Group" }, item.held_types)
      assert_equal 2, item.unit_count
      assert_equal [ 1, 1 ], [ item.ends_kept, kept ]
    end

    should "say what would still be refused once each held type is given a new id" do
      as_tenant { @system.retire_unit(@payments, effective_on: @today) }

      held, refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).held_choice("plan-apply") }

      assert_equal({ @group => "Group" }, held)
      assert_equal "Payments is retired too, so change its retirement back first", refusal
    end

    should "send either part on its own to the whole change, where the type is chosen" do
      as_tenant do
        OrgUnitActivity.caused_by("plan-apply").where(event_type: "UnitRetired").find_each do |entry|
          handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
          assert_equal OrgGraph::ChangeBackHandler::WHOLE_RETIREMENT, handler.refusal(entry)
          assert_refused(OrgGraph::ChangeBackHandler::WHOLE_RETIREMENT) { handler.change_back(entry, held_kinds: { @group => :new_id }) }
        end
      end
    end

    should "refuse to leave the type out, writing nothing" do
      as_tenant do
        handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_no_difference -> { structure_events.count } do
          assert_refused("Basket comes back in the same change and is a Group, so bring Group back under a new id instead") do
            handler.change_back_group("plan-apply", held_kinds: { @group => :leave_out })
          end
        end
      end
    end

    should "refuse a choice for a type the change brings back none of" do
      as_tenant do
        assert_refused("Only a type of a structure this brings back can be left out or given a new id") do
          OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply", held_kinds: { @team => :new_id, SecureRandom.uuid_v7 => :new_id })
        end
      end
    end
  end

  private

  # The unit's structure holds Group; the unit retires, withdrawing it, and
  # Hub's structure holds Group for a day before letting it go.
  def retire_after_hub_held_group(also: nil, still_held: false)
    declare_structure(@checkout, @group, also:)
    declare_structure(@hub, SecureRandom.uuid_v7, name: "Band")
    yield if block_given?
    as_tenant { @system.retire_unit(@checkout, effective_on: @retired_on) }
    retirement = structure_events.of_type([ OrgGraph::Events::UnitRetired ]).last
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    as_tenant do
      @admin.add_level(@group, "Group", effective_on: @retired_on + 1, structure_unit_id: @hub)
      @admin.remove_level(@group, effective_on: @today, structure_unit_id: @hub) unless still_held
    end
    [ retirement.event_id, withdrawal ]
  end

  # Retires Checkout, has Hub hold the type for a day, and changes the retirement back with the type under a new id.
  def held_then_changed_back(level_id, cause_id, retired_on:)
    OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:).retire_unit(@checkout, effective_on: retired_on)
    @admin.add_level(level_id, "Group", effective_on: retired_on + 1, structure_unit_id: @hub)
    @admin.remove_level(level_id, effective_on: retired_on + 2, structure_unit_id: @hub)
    OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id, held_kinds: { level_id => :new_id })
    OrgTaxonomyLevel.find_by!(structure_unit_id: @checkout, name: "Group").id
  end

  def declare_structure(unit_id, level_id, name: "Group", also: nil)
    as_tenant do
      @admin.declare_structure(unit_id, levels: [ { level_id:, name:, parent_level_ids: [], top: true }, *Array.wrap(also) ],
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

  def basket_kinds
    as_tenant do
      OrgFactPeriod.current.where(subject_type: "unit", subject_id: @basket, fact: "level").order(:effective_from)
                   .map { [ it.effective_from, it.effective_to, it.value&.dig("level_id") ] }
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
