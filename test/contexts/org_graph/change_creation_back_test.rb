# frozen_string_literal: true

require "test_helper"

# Changing back a request that created a unit: the rest of the request goes
# back first, then the unit retires
# ([#892](https://github.com/espaliahq/espalia/issues/892)), on its first day when the
# request also retired it ([#1013](https://github.com/espaliahq/espalia/issues/1013)).
class OrgGraph::ChangeCreationBackTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @admin_context = as_tenant do
      tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
      AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    end
    @today = Date.current
    @start = @today - 10
    @tribe, @squad, @pod, @group = Array.new(4) { SecureRandom.uuid_v7 }
    @basket, @aisle = Array.new(2) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.add_level(@tribe, "Tribe", effective_on: @start)
      @system.add_level(@squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: @start)
      @system.add_level(@pod, "Pod", parent_ids: [ @squad ], top: false, effective_on: @start)
      @ada, @grace = create_list(:person, 2, tenant: @tenant)
      [ @ada, @grace ].each { @people.record_person(it.id, provider: "espalia", effective_on: @start.to_s, employment_status: "employed") }
    end
    @payments = create_unit("Payments", @tribe)
    @checkout = create_unit("Checkout", @squad, parent_id: @payments)
  end

  should "retire the unit and end the memberships the request gave it" do
    request do |structure, people|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      people.set_membership(@ada.id, @basket, provider: "espalia", effective_on: @start.to_s)
    end

    change_back_whole

    assert_equal @start, unit(@basket).retired_on
    assert_empty as_tenant { OrgMembership.where(unit_id: @basket) }
  end

  should "retire a sub-unit the request created before its parent" do
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @start)
    end

    change_back_whole

    assert unit(@basket).retired_on
    assert unit(@aisle).retired_on
    retired = structure_events.of_type([ OrgGraph::Events::UnitRetired ]).map { it.data[:unit_id] }
    assert_equal [ @aisle, @basket ], retired.last(2)
  end

  should "move back a unit the request moved into the new one, then retire it" do
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @tribe, effective_on: @start)
      structure.move_unit(@checkout, @basket, effective_on: @start)
    end

    change_back_whole

    assert_equal @payments, unit(@checkout).parent_id
    assert unit(@basket).retired_on
  end

  should "retire the unit no earlier than the last part of the request it touched" do
    joined_on = @today - 3
    request do |structure, people|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      people.set_membership(@ada.id, @basket, provider: "espalia", effective_on: joined_on.to_s)
    end

    change_back_whole

    assert_equal joined_on, unit(@basket).retired_on
    assert_empty as_tenant { OrgMembership.where(unit_id: @basket) }
  end

  should "say the unit's creation was changed back, and mark the creation" do
    request { it.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start) }

    change_back_whole

    feed = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@basket), actor: @admin_context).items }
    assert_equal "Changed back the unit's creation", feed.first.parts.first.description
    assert as_tenant { OrgUnitActivity.find_by(cause_id: "plan-apply", event_type: "UnitCreated").changed_back? }
  end

  should "change back a creation alone in its change on its own" do
    request { it.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start) }
    created = as_tenant { OrgUnitActivity.find_by(cause_id: "plan-apply", event_type: "UnitCreated") }

    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(created) }

    assert unit(@basket).retired_on
  end

  should "change back a creation alone once the rest of its change was changed back on its own" do
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.rename_unit(@checkout, "Till", effective_on: @start)
    end
    renamed, created = as_tenant { %w[UnitRenamed UnitCreated].map { OrgUnitActivity.find_by(cause_id: "plan-apply", event_type: it) } }
    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(renamed) }

    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(created) }

    assert unit(@basket).retired_on
    assert_equal "Checkout", unit(@checkout).name
  end

  should "retire a creation changed back alone on its first day once a later part was changed back on its own day" do
    owned_on = @start + 2
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.add_unit_owner(@basket, @ada.id, effective_on: owned_on)
    end
    owned, created = as_tenant { %w[UnitOwnerAdded UnitCreated].map { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: it) } }
    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(owned) }

    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(created) }

    assert_equal @start, unit(@basket).retired_on
  end

  should "retire a created unit on its first day when its owner add, restored on a later day, goes back on its own" do
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.add_unit_owner(@basket, @ada.id, effective_on: @start)
    end
    handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
    as_tenant do
      owned = OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitOwnerAdded")
      handler.change_back(owned)
      handler.change_back(OrgUnitActivity.find_by!(changes_back_id: owned.event_id), effective_on: @start + 3)
    end

    change_back_whole

    assert_equal @start, unit(@basket).retired_on
    assert_not_includes as_tenant { unit(@basket).own_owners.ids }, @ada.id
    assert_empty basket_changes_between(@start + 1, @start + 4)
  end

  should "change back the change back that withdrew an owner add restored on a later day, as the unit stood before" do
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.add_unit_owner(@basket, @ada.id, effective_on: @start)
    end
    handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
    as_tenant do
      owned = OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitOwnerAdded")
      handler.change_back(owned)
      handler.change_back(OrgUnitActivity.find_by!(changes_back_id: owned.event_id), effective_on: @start + 3)
    end
    owners = basket_owners_by_day
    change_back_whole
    inverse_cause = cause_of("UnitRetired")

    assert_nil as_tenant { handler.group_refusal(inverse_cause) }
    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(inverse_cause) }

    assert_nil unit(@basket).retired_on
    assert_equal owners, basket_owners_by_day
    columns = OrgFactPeriod.column_names - %w[id]
    live = as_tenant { OrgFactPeriod.order(*columns).pluck(*columns) }
    as_tenant { Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::History, tenant: @tenant) }
    assert_equal live, as_tenant { OrgFactPeriod.order(*columns).pluck(*columns) }
    assert_equal as_tenant { OrgUnit.find(@basket).own_owners.ids.sort }, basket_owners_by_day.fetch(@start + 5)
  end

  should "retire a creation changed back alone after the last change back of a part changed back more than once" do
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.add_unit_owner(@basket, @ada.id, effective_on: @start + 2)
    end
    handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
    as_tenant do
      step = OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitOwnerAdded")
      [ @start + 5, @start + 5, @start + 7 ].each do |day|
        handler.change_back(step, effective_on: day)
        step = OrgUnitActivity.find_by!(changes_back_id: step.event_id)
      end
      handler.change_back(OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitCreated"))
    end

    assert_equal @start + 7, unit(@basket).retired_on
  end

  should "move a unit back on the named day, past a rule that held it out of its old place before then" do
    as_tenant do
      @system.add_level(@group, "Group", effective_on: @start)
      @system.set_kind_parents(@squad, parent_ids: [ @tribe, @group ], top: false, effective_on: @start)
    end
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @group, effective_on: @start)
      structure.move_unit(@checkout, @basket, effective_on: @start)
    end
    as_tenant do
      @system.set_kind_parents(@squad, parent_ids: [ @group ], top: false, effective_on: @start + 2)
      @system.set_kind_parents(@squad, parent_ids: [ @tribe, @group ], top: false, effective_on: @start + 3)
    end

    as_tenant do
      OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply", effective_on: @start + 3)
    end

    assert_equal @payments, unit(@checkout).parent_id
    assert_equal @start + 3, unit(@basket).retired_on
  end

  should "count no day a unit was live once its creation is changed back on its day" do
    guild = SecureRandom.uuid_v7
    core = create_unit("Core", @tribe)
    as_tenant { @system.add_level(guild, "Guild", effective_on: @start) }
    request { it.create_unit(@basket, "Basket", level_id: @squad, parent_id: core, effective_on: @start) }
    change_back_whole

    as_tenant { @system.change_unit_kind(core, guild, effective_on: @start.to_s) }
    assert_equal guild, as_tenant { OrgUnit.find(core).level_id }
  end

  should "date a parent's last change without a sub-unit's retirement that was changed back" do
    core = create_unit("Core", @tribe)
    lane = create_unit("Lane", @squad, parent_id: core)
    request { it.retire_unit(lane, effective_on: @today) }
    change_back_whole
    as_tenant do
      @system.retire_unit(lane, effective_on: (@start + 1).to_s)
      @system.retire_unit(core, effective_on: (@start + 1).to_s)
    end

    assert_equal @start + 1, unit(core).retired_on
  end

  context "a request that created and retired the same unit" do
    should "leave no day the unit was live or retired" do
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      assert_equal [ @start, @start ], [ unit(@basket).created_on, unit(@basket).retired_on ]
      assert_empty basket_changes_between(@start - 1, @today + 1)
      request_rows = as_tenant { OrgUnitActivity.where(unit_id: @basket, cause_id: "plan-apply").to_a }
      assert_equal %w[UnitCreated UnitRetired], request_rows.map(&:event_type).sort
      assert request_rows.all?(&:changed_back?)
    end

    should "take back the memberships the request gave it" do
      request do |structure, people|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        people.set_membership(@ada.id, @basket, provider: "espalia", effective_on: @start.to_s)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      assert_not as_tenant { OrgMembership.exists?(person_id: @ada.id, unit_id: @basket) }
      assert_empty basket_changes_between(@start - 1, @today + 1)
    end

    should "leave no day for a sub-unit created and retired beneath it" do
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @start)
        structure.retire_unit(@aisle, effective_on: @today)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      assert_equal [ @start, @start ], [ unit(@basket).retired_on, unit(@aisle).retired_on ]
      changes = as_tenant { OrgGraph::ChangesBetween.new(context: @admin_context, from: @start - 1, to: @today + 1).call.changes }
      assert_empty changes.select { [ @basket, @aisle ].include?(it.unit_id) }
    end

    should "let a type the unit held go from its first day" do
      crew = SecureRandom.uuid_v7
      as_tenant { @system.add_level(crew, "Crew", parent_ids: [ @tribe ], top: false, effective_on: @start) }
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: crew, parent_id: @payments, effective_on: @start)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      as_tenant { @system.remove_level(crew, effective_on: @start.to_s) }
      assert_not as_tenant { OrgTaxonomyLevel.exists?(id: crew) }
    end

    should "put back a membership the request ended before the unit retires" do
      request do |structure, people|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        people.set_membership(@ada.id, @basket, provider: "espalia", effective_on: @start.to_s)
        people.end_membership(@ada.id, @basket, provider: "espalia", effective_on: (@start + 5).to_s)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      assert_not as_tenant { OrgMembership.exists?(person_id: @ada.id, unit_id: @basket) }
      assert_empty basket_changes_between(@start - 1, @today + 1)
    end

    should "count no day the unit was live when its parent's type changes after" do
      guild = SecureRandom.uuid_v7
      core = create_unit("Core", @tribe)
      as_tenant { @system.add_level(guild, "Guild", effective_on: @start) }
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: core, effective_on: @start)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      as_tenant { @system.change_unit_kind(core, guild, effective_on: @start.to_s) }
      assert_equal guild, as_tenant { OrgUnit.find(core).level_id }
    end

    {
      "renamed" => ->(structure, _) { structure.rename_unit(@basket, "Trolley", effective_on: @start + 3) },
      "moved" => ->(structure, _) { structure.move_unit(@basket, @hall, effective_on: @start + 3) },
      "retyped" => ->(structure, _) { structure.change_unit_kind(@basket, @crew, effective_on: @start + 3) },
      "gave an owner to" => ->(structure, _) { structure.add_unit_owner(@basket, @ada.id, effective_on: @start + 3) },
      "gave an owner to and took them from" => lambda { |structure, _|
        structure.add_unit_owner(@basket, @ada.id, effective_on: @start + 3)
        structure.remove_unit_owner(@basket, @ada.id, effective_on: @start + 5)
      },
      "gave a member to" => ->(_, people) { people.set_membership(@ada.id, @basket, provider: "espalia", effective_on: (@start + 3).to_s) }
    }.each do |change, write|
      should "leave no day the unit was live or retired when the request #{change} it on a later day" do
        later_day_setup
        request do |structure, people|
          structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
          instance_exec(structure, people, &write)
          structure.retire_unit(@basket, effective_on: @today)
        end
        change_back_whole

        assert_equal [ @start, @start ], [ unit(@basket).created_on, unit(@basket).retired_on ]
        assert_empty basket_changes_between(@start - 1, @today + 1)
        assert_not as_tenant { OrgMembership.exists?(unit_id: @basket) }
        assert_empty as_tenant { OrgFactPeriod.current.where(subject_id: @basket).pluck(:fact, :value) }
        assert as_tenant { OrgUnitActivity.where(unit_id: @basket, cause_id: "plan-apply").all?(&:changed_back?) }
        assert_not as_tenant { OrgGraph::AsOf.new(context: @admin_context, date: @start + 3).call.then { it.units + it.retired_units }.map(&:id).include?(@basket) }
        as_tenant { [ @core, @hall ].each { @system.change_unit_kind(it, @guild, effective_on: @start.to_s) } }
        assert_equal [ @guild, @guild ], [ @core, @hall ].map { unit(it).level_id }
      end
    end

    should "keep the unit live while a sub-unit the request created beneath it on a later day lives on" do
      later_day_setup
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
        structure.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @start + 3)
        structure.move_unit(@aisle, @checkout, effective_on: @start + 5)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      assert_equal [ @start + 5, @start + 5 ], [ unit(@basket).retired_on, unit(@aisle).retired_on ]
      snapshot = as_tenant { OrgGraph::AsOf.new(context: @admin_context, date: @start + 4).call }
      assert_equal @basket, snapshot.units.find { it.id == @aisle }.parent_id
      assert_includes snapshot.units.map(&:id), @basket
    end

    should "retire the unit when a sub-unit it held leaves, not on a later rename that goes back on its own day" do
      later_day_setup
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
        structure.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @start + 3)
        structure.move_unit(@aisle, @checkout, effective_on: @start + 5)
        structure.rename_unit(@basket, "Trolley", effective_on: @start + 8)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      assert_equal [ @start + 5, @start + 5 ], [ unit(@basket).retired_on, unit(@aisle).retired_on ]
      assert_equal [ :unit_retired ], basket_changes_between(@start + 5, @today + 1).map(&:kind)
    end

    should "keep the unit live past a sub-unit that leaves, up to the day a later rename is in force again" do
      later_day_setup
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
        structure.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @start + 3)
        structure.move_unit(@aisle, @checkout, effective_on: @start + 5)
        structure.rename_unit(@basket, "Trolley", effective_on: @start + 6)
      end
      as_tenant do
        handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        handler.change_back(OrgUnitActivity.find_by!(unit_id: @basket, event_type: "UnitRenamed", changes_back_id: nil))
        handler.change_back(OrgUnitActivity.where.not(changes_back_id: nil).find_by!(unit_id: @basket, event_type: "UnitRenamed"),
                            effective_on: @start + 8)
      end
      request { it.retire_unit(@basket, effective_on: @today) }
      change_back_whole

      assert_equal [ @start + 8, @start + 5 ], [ unit(@basket).retired_on, unit(@aisle).retired_on ]
    end

    should "retire the unit on a part's own change back, not on a later rename that goes back on its own day" do
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.add_unit_owner(@basket, @ada.id, effective_on: @start + 3)
        structure.rename_unit(@basket, "Trolley", effective_on: @start + 8)
      end
      part = as_tenant { OrgUnitActivity.find_by!(unit_id: @basket, event_type: "UnitOwnerAdded") }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(part, effective_on: @start + 6) }
      request { it.retire_unit(@basket, effective_on: @today) }
      change_back_whole

      assert_equal @start + 6, unit(@basket).retired_on
    end

    {
      "an owner" => [ ->(structure, _) { structure.add_unit_owner(@basket, @ada.id, effective_on: @start + 3) }, "UnitOwnerAdded" ],
      "a member" => [ ->(_, people) { people.set_membership(@ada.id, @basket, provider: "espalia", effective_on: (@start + 3).to_s) },
                      "MembershipSet" ]
    }.each do |given, (write, event_type)|
      should "keep the unit live up to the change back of #{given} the request gave it, changed back on its own first" do
        request do |structure, people|
          structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
          instance_exec(structure, people, &write)
        end
        part = as_tenant { OrgUnitActivity.find_by!(unit_id: @basket, event_type:) }
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(part, effective_on: @start + 6) }
        request { it.retire_unit(@basket, effective_on: @today) }
        change_back_whole

        assert_equal @start + 6, unit(@basket).retired_on
      end
    end

    should "keep the unit live up to the day a later rename the request made is in force again" do
      later_day_setup
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
        structure.rename_unit(@basket, "Trolley", effective_on: @start + 3)
      end
      as_tenant do
        handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        handler.change_back(OrgUnitActivity.find_by!(unit_id: @basket, event_type: "UnitRenamed", changes_back_id: nil))
        handler.change_back(OrgUnitActivity.where.not(changes_back_id: nil).find_by!(unit_id: @basket, event_type: "UnitRenamed"),
                            effective_on: @start + 6)
      end
      request { it.retire_unit(@basket, effective_on: @today) }
      change_back_whole

      assert_equal @start + 6, unit(@basket).retired_on
    end

    should "refuse with the reason a unit the request renamed has gone, when another request retired it" do
      later_day_setup
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
        structure.rename_unit(@hall, "Hallway", effective_on: @start + 2)
        structure.retire_unit(@basket, effective_on: @today)
      end
      as_tenant { OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "other").retire_unit(@hall, effective_on: @start + 5) }
      refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }

      assert_not_equal "Unit is retired", refusal
      assert_includes refusal, "Hallway"
    end

    {
      "a rename" => [ ->(structure) { structure.rename_unit(@basket, "Trolley", effective_on: @start + 3) }, "UnitRenamed" ],
      "an owner" => [ ->(structure) { structure.add_unit_owner(@basket, @ada.id, effective_on: @start + 3) }, "UnitOwnerAdded" ],
      "a move" => [ ->(structure) { structure.move_unit(@basket, @hall, effective_on: @start + 3) }, "UnitMoved" ]
    }.each do |given, (write, event_type)|
      should "leave no day the unit was live when #{given} the request made was changed back on its own day first" do
        later_day_setup
        request do |structure|
          structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
          instance_exec(structure, &write)
        end
        as_tenant do
          part = OrgUnitActivity.find_by!(unit_id: @basket, event_type:)
          OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(part)
        end
        request { it.retire_unit(@basket, effective_on: @today) }
        change_back_whole

        assert_equal @start, unit(@basket).retired_on
        assert_empty basket_changes_between(@start - 1, @today + 1)
      end
    end

    should "leave no day the unit was live when a part the request made was changed back, restored and withdrawn" do
      later_day_setup
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
        structure.rename_unit(@basket, "Trolley", effective_on: @start + 3)
      end
      as_tenant do
        handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        handler.change_back(OrgUnitActivity.find_by!(unit_id: @basket, event_type: "UnitRenamed", changes_back_id: nil))
        back = OrgUnitActivity.where.not(changes_back_id: nil).find_by!(unit_id: @basket, event_type: "UnitRenamed")
        handler.change_back(back, effective_on: @start + 6)
        handler.change_back(OrgUnitActivity.find_by!(changes_back_id: back.event_id))
      end
      request { it.retire_unit(@basket, effective_on: @today) }
      change_back_whole

      assert_equal @start, unit(@basket).retired_on
      assert_empty basket_changes_between(@start - 1, @today + 1)
    end

    should "name the later change, not the day, when another request moved on a unit the request moved through it" do
      later_day_setup
      parent = unit(@checkout).parent_id
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @tribe, effective_on: @start)
        structure.move_unit(@checkout, @basket, effective_on: @start + 2)
        structure.move_unit(@checkout, parent, effective_on: @start + 3)
        structure.retire_unit(@basket, effective_on: @today)
      end
      as_tenant { OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "other").move_unit(@checkout, @hall, effective_on: @start + 5) }

      reason = "Moving Checkout on #{@start + 5} replaced this since, so it can't be changed back"
      assert_equal reason, as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
      assert_raises(RuntimeError, match: reason) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
      end
    end

    should "leave no day for a sub-unit the request created and retired beneath it on a later day" do
      later_day_setup
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @core, effective_on: @start)
        structure.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @start + 3)
        structure.retire_unit(@aisle, effective_on: @today)
        structure.retire_unit(@basket, effective_on: @today)
      end
      change_back_whole

      assert_equal [ @start, @start + 3 ], [ unit(@basket).retired_on, unit(@aisle).retired_on ]
      changes = as_tenant { OrgGraph::ChangesBetween.new(context: @admin_context, from: @start - 1, to: @today + 1).call.changes }
      assert_empty changes.select { [ @basket, @aisle ].include?(it.unit_id) }
    end

    {
      "someone else joined it" => [ "Trolley", lambda { @people.set_membership(@grace.id, @basket, provider: "espalia", effective_on: (@start + 5).to_s) } ],
      "another change renamed it" => [ "Cart", -> { @system.rename_unit(@basket, "Cart", effective_on: @start + 5) } ],
      "a unit from outside the request sat beneath it" => [ "Trolley", lambda {
        aisle = SecureRandom.uuid_v7
        @system.create_unit(aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @start + 5)
        @system.retire_unit(aisle, effective_on: @start + 6)
      } ]
    }.each do |change, (name, outside)|
      should "refuse a request that renamed the unit on a later day once #{change} between" do
        request do |structure|
          structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
          structure.rename_unit(@basket, "Trolley", effective_on: @start + 3)
        end
        as_tenant { instance_exec(&outside) }
        request { it.retire_unit(@basket, effective_on: @today) }

        assert_refused_whole("#{name} has changed since it was created, so its creation can't be changed back")
      end
    end
  end

  should "show no change to the unit between days around a creation changed back on its own day" do
    create_basket
    change_back_whole

    assert_empty basket_changes_around_start
  end

  should "keep the returned unit's history, as its return doesn't change back again" do
    create_basket
    change_back_whole
    change_back_whole(cause_of("UnitRetired"))

    assert as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal(cause_of("UnitReinstated")) }
    assert_equal [ :unit_created ], basket_changes_around_start.map(&:kind)
  end

  should "show no change to a unit whose creation and same-day move are changed back on its day" do
    core = create_unit("Core", @tribe)
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.move_unit(@basket, core, effective_on: @start)
    end
    change_back_whole

    assert_empty basket_changes_around_start
  end

  should "show a returned unit's same-day move and rename once the request's change back is changed back" do
    core = create_unit("Core", @tribe)
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
      structure.move_unit(@basket, core, effective_on: @start)
      structure.rename_unit(@basket, "Trolley", effective_on: @start)
    end
    change_back_whole
    change_back_whole(cause_of("UnitRetired"))

    snapshot = as_tenant { OrgGraph::AsOf.new(context: @admin_context, date: @start).call }
    basket = snapshot.units.find { it.id == @basket }
    assert_equal [ "Trolley", core ], [ unit(@basket).name, unit(@basket).parent_id ]
    assert_equal [ "Trolley", core ], [ basket.name, basket.parent_id ]
  end

  should "show the unit created again once its creation's change back is itself changed back" do
    create_basket
    change_back_whole
    change_back_whole(as_tenant { OrgUnitActivity.find_by(unit_id: @basket, event_type: "UnitRetired").cause_id })

    assert_equal [ [ :unit_created, @start ] ], basket_changes_around_start.map { [ it.kind, it.effective_on ] }
    assert_equal "Basket", unit(@basket).name
  end

  should "retire a sub-unit the request created and moved out before the parent it moves back into" do
    crew = SecureRandom.uuid_v7
    as_tenant { @system.add_level(crew, "Crew", parent_ids: [ @pod, @tribe ], top: false, effective_on: @start) }
    request do |structure|
      structure.create_unit(@basket, "Basket", level_id: @pod, parent_id: @checkout, effective_on: @start)
      structure.create_unit(@aisle, "Aisle", level_id: crew, parent_id: @basket, effective_on: @start)
      structure.move_unit(@aisle, @payments, effective_on: @start)
    end

    change_back_whole

    assert unit(@basket).retired_on
    assert unit(@aisle).retired_on
    assert_equal @basket, unit(@aisle).parent_id
  end

  should "show the unit live from its first day again once its creation's change back is changed back" do
    create_basket
    change_back_whole
    change_back_whole(as_tenant { OrgUnitActivity.find_by(unit_id: @basket, event_type: "UnitRetired").cause_id })

    snapshot = as_tenant { OrgGraph::AsOf.new(context: @admin_context, date: @start).call }

    assert_includes snapshot.units.map(&:id), @basket
  end

  should "retire the unit again when its creation's change back was itself changed back" do
    create_basket
    change_back_whole
    change_back_whole(as_tenant { OrgUnitActivity.find_by(unit_id: @basket, event_type: "UnitRetired").cause_id })

    assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
    change_back_whole

    assert unit(@basket).retired_on
    (@start..@start + 3).each do |date|
      snapshot = as_tenant { OrgGraph::AsOf.new(context: @admin_context, date:).call }
      assert_not_includes snapshot.units.map(&:id), @basket
    end
  end

  context "refusing" do
    should "refuse a creation changed back alone when its change did more" do
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.rename_unit(@checkout, "Till", effective_on: @start)
      end
      created = as_tenant { OrgUnitActivity.find_by(cause_id: "plan-apply", event_type: "UnitCreated") }

      error = assert_raises(RuntimeError) { as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(created) } }
      assert_match(/change the whole change back/, error.message)
      assert_nil unit(@basket).retired_on
    end

    should "refuse a creation changed back alone while its same-day rename of the unit stands" do
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.rename_unit(@basket, "Trolley", effective_on: @start)
      end
      created = as_tenant { OrgUnitActivity.find_by(cause_id: "plan-apply", event_type: "UnitCreated") }

      error = assert_raises(RuntimeError) { as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(created) } }
      assert_match(/change the whole change back/, error.message)
      assert_nil unit(@basket).retired_on
    end

    should "refuse once a later change renamed the unit" do
      create_basket
      as_tenant { @system.rename_unit(@basket, "Trolley", effective_on: @today) }

      assert_refused_whole("Trolley has changed since it was created, so its creation can't be changed back")
    end

    should "refuse once someone else joined the unit" do
      create_basket
      as_tenant { @people.set_membership(@grace.id, @basket, provider: "espalia", effective_on: @today.to_s) }

      assert_refused_whole("Basket has changed since it was created, so its creation can't be changed back")
    end

    should "refuse once a member the request added has left" do
      request do |structure, people|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        people.set_membership(@ada.id, @basket, provider: "espalia", effective_on: @start.to_s)
      end
      as_tenant { @people.leave(@ada.id, provider: "espalia", effective_on: (@today - 1).to_s) }

      assert_refused_whole("Basket has changed since it was created, so its creation can't be changed back")
    end

    should "refuse once a unit from outside the request sits beneath it" do
      create_basket
      as_tenant { @system.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @today) }

      assert_refused_whole("Basket has changed since it was created, so its creation can't be changed back")
    end

    should "refuse once a unit from outside the request was created beneath it, even one retired since" do
      create_basket
      as_tenant do
        @system.create_unit(@aisle, "Aisle", level_id: @pod, parent_id: @basket, effective_on: @today - 2)
        @system.retire_unit(@aisle, effective_on: @today - 1)
      end

      assert_refused_whole("Basket has changed since it was created, so its creation can't be changed back")
    end

    should "refuse a named day earlier than the last part the change back undoes" do
      owner = as_tenant { create(:person, tenant: @tenant) }
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.add_unit_owner(@basket, owner.id, effective_on: @today - 2)
      end
      written = structure_events.to_a.size

      error = assert_raises(RuntimeError) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply", effective_on: @today - 5) }
      end
      assert_equal "Basket can't retire before #{(@today - 2).iso8601}, the last change this undoes", error.message
      assert_equal written, structure_events.to_a.size
    end

    should "refuse a creation that came with a change to a unit's own structure" do
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.declare_structure(@payments, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                               conversion: { @squad => @group }, effective_on: @start)
      end

      assert_refused_whole("This came with a change to a unit's own structure, which can't be changed back yet")
    end

    should "refuse a creation that came with a move between structures" do
      core = create_unit("Core", @tribe)
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: @admin_context)
                                         .declare_structure(core, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                                                  conversion: {}, effective_on: @start)
      end
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start)
        structure.move_unit(@checkout, core, conversion: { @squad => @group }, effective_on: @start)
      end

      assert_refused_whole("This came with a move between structures, which can't be changed back yet")
    end

    should "refuse the whole change, writing nothing, to someone who may change back the rest but not retire the unit" do
      owner = as_tenant { create(:person, tenant: @tenant) }
      as_tenant { @system.add_unit_owner(@checkout, owner.id, effective_on: @start) }
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @tribe, effective_on: @start)
        structure.rename_unit(@checkout, "Till", effective_on: @start)
      end
      actor = member_context(owner)
      written = structure_events.to_a.size

      assert_match(/can change Basket/, as_tenant { OrgGraph::ChangeBackHandler.new(actor:).group_refusal("plan-apply") })
      assert_raises(OrgGraph::Authorization::Refused) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor:).change_back_group("plan-apply") }
      end
      assert_equal written, structure_events.to_a.size
      assert_equal "Till", unit(@checkout).name
    end

    should "change back a request whose move was restored on a later day, withdrawing the restoration" do
      parent = unit(@checkout).parent_id
      request do |structure|
        structure.create_unit(@basket, "Basket", level_id: @tribe, effective_on: @start)
        structure.move_unit(@checkout, @basket, effective_on: @start)
      end
      moved = as_tenant { OrgUnitActivity.find_by(cause_id: "plan-apply", event_type: "UnitMoved", unit_id: @checkout) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(moved, effective_on: @today - 2) }
      moved_back = as_tenant { OrgUnitActivity.find_by(changes_back_id: moved.event_id, unit_id: @checkout) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(moved_back, effective_on: @today - 2) }

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_equal [ parent, parent ], [ @start, @today ].map { structure.send(:parent_on, @checkout, it.to_s) }
      assert unit(@basket).retired_on
    end
  end

  private

  def later_day_setup
    @crew, @guild = Array.new(2) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.add_level(@crew, "Crew", parent_ids: [ @tribe ], top: false, effective_on: @start)
      @system.add_level(@guild, "Guild", effective_on: @start)
    end
    @core = create_unit("Core", @tribe)
    @hall = create_unit("Hall", @tribe)
  end

  def basket_owners_by_day
    (@start - 1..@start + 5).to_h do |date|
      snapshot = as_tenant { OrgGraph::AsOf.new(context: @admin_context, date:).call }
      [ date, snapshot.units.find { it.id == @basket }&.owner_ids ]
    end
  end

  def cause_of(event_type) = as_tenant { OrgUnitActivity.where(unit_id: @basket, event_type:).last.cause_id }

  def basket_changes_between(from, to)
    as_tenant { OrgGraph::ChangesBetween.new(context: @admin_context, from:, to:).call.changes }.select { it.unit_id == @basket }
  end

  def basket_changes_around_start
    as_tenant { OrgGraph::ChangesBetween.new(context: @admin_context, from: @start - 1, to: @start + 1).call.changes }
      .select { it.unit_id == @basket }
  end

  def create_basket
    request { it.create_unit(@basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @start) }
  end

  def request
    as_tenant do
      yield OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply"),
            OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
    end
  end

  def change_back_whole(cause_id = "plan-apply")
    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      assert_nil change_back.group_refusal(cause_id)
      change_back.change_back_group(cause_id)
    end
  end

  # The preview and the write give the same reason, and the write leaves nothing behind.
  def assert_refused_whole(reason)
    written = structure_events.to_a.size
    assert_equal reason, as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
    assert_raises(RuntimeError, match: reason) do
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
    end
    assert_equal written, structure_events.to_a.size
  end

  def member_context(person)
    user = create(:user)
    as_tenant { AuthorizationContext.new(user:, tenant_user: create(:tenant_user, tenant: @tenant, user:, person:), person:) }
  end

  def create_unit(name, level_id, parent_id: nil)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: @start) }
    unit_id
  end

  def unit(unit_id) = as_tenant { OrgUnit.find(unit_id) }

  def structure_events = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
