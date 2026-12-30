# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"
require_relative "../../support/stranded_membership"

# Changing back a unit's retirement, in the structure itself: the unit and any
# structure it gave up come back from the retirement's date
# ([#496](https://github.com/espaliahq/espalia/issues/496)).
class OrgGraph::ChangeRetirementBackTest < ActiveSupport::TestCase
  include RebuildLock
  include StrandedMembership
  include OlderOrgGraphStreams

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

  should "declare the structure a retirement dated after today withdrew again, on that same date" do
    declare_group(@checkout)
    tomorrow = @today + 1
    retirement_id = retire(@checkout, on: tomorrow)
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    assert_equal tomorrow.iso8601, withdrawal.data[:effective_on]

    reinstated = change_back(@checkout, retirement_id, on: tomorrow, levels: withdrawal.data[:previous_levels],
                                                       withdrawal_id: withdrawal.event_id)

    assert_not reinstated.unit(@checkout).retired
    assert_equal [ @group ], reinstated.declared_structures.fetch(@checkout).kinds.map(&:id)
  end

  should "change back a retirement dated after today on the page and in the write alike" do
    declare_group(@checkout)
    retire(@checkout, on: @today + 1)
    cause_id = latest_cause(@checkout)

    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      assert_nil change_back.group_refusal(cause_id)
      change_back.change_back_group(cause_id)
    end

    assert_not as_tenant { OrgGraph::Repository.new.load_structure.unit(@checkout).retired }
  end

  should "refuse any withdrawal given for a retirement written before retirements named their structure (#815)" do
    declare_group(@checkout)
    hub = create_unit("Hub", @tribe)
    declare_group(hub, level_id: SecureRandom.uuid_v7)
    as_tenant { @admin.withdraw_structure(hub, conversion: {}, effective_on: @start + 1) }
    others = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    pod = create_unit("Pod", @squad, parent_id: @payments)
    as_tenant { @system.move_unit(pod, hub, effective_on: @start + 1) }
    moved = structure_events.of_type([ OrgGraph::Events::UnitMoved ]).last
    as_tenant { @system.move_unit(pod, @payments, effective_on: @start + 1, changed_back_id: moved.event_id) }
    move_back = structure_events.of_type([ OrgGraph::Events::UnitMoved ]).last
    unlinked { as_tenant { @system.retire_unit(@checkout, effective_on: @retired_on) } }
    own = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    assert_equal @checkout, own.data[:structure_unit_id]

    [ own.event_id, others.event_id, move_back.event_id, SecureRandom.uuid_v7 ].each do |withdrawal_id|
      assert_refused("Checkout's retirement was recorded before retirements named their structure, so it can't be matched to a withdrawal") do
        change_back(@checkout, latest_retirement_id, levels: own.data[:previous_levels], withdrawal_id:)
      end
    end
  end

  should "refuse to change a withdrawal back from one that isn't its own, whoever asks (#815)" do
    hub = create_unit("Hub", @tribe)
    declare_group(hub, level_id: SecureRandom.uuid_v7)
    as_tenant { @admin.withdraw_structure(hub, conversion: {}, effective_on: @today) }
    hubs = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    declare_group(@checkout)
    as_tenant { @admin.withdraw_structure(@checkout, conversion: {}, effective_on: @today) }
    own = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last

    [ hubs.event_id, SecureRandom.uuid_v7 ].each do |changed_back_id|
      assert_refused("That isn't a withdrawal of Checkout's structure") do
        as_tenant do
          OrgGraph::Repository.new.load_structure.change_withdrawal_back(
            @checkout, levels: own.data[:previous_levels], kinds: {}, changed_back_id:, effective_on: @today
          )
        end
      end
    end
  end

  should "still refuse to change a withdrawal back after today on its own" do
    declare_group(@checkout)
    as_tenant { @admin.withdraw_structure(@checkout, conversion: {}, effective_on: @today) }
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last

    assert_refused("A structure can't change after today. Date it today or earlier") do
      as_tenant do
        OrgGraph::Repository.new.load_structure.change_withdrawal_back(
          @checkout, levels: withdrawal.data[:previous_levels], kinds: {}, changed_back_id: withdrawal.event_id,
                     effective_on: @today + 1
        )
      end
    end
  end

  should "name the structure it withdrew, and refuse any other withdrawal" do
    as_tenant do
      @admin.declare_structure(@checkout, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                           conversion: {}, effective_on: @start)
    end
    retirement_id = retire(@checkout)
    withdrawal, retirement = structure_events.backward.limit(2).to_a.reverse
    assert_equal withdrawal.event_id, retirement.data[:withdrawal_id]

    assert_refused("That isn't the structure Checkout's retirement withdrew") do
      change_back(@checkout, retirement_id, levels: withdrawal.data[:previous_levels], withdrawal_id: SecureRandom.uuid_v7)
    end
    assert_refused("That isn't the structure Checkout's retirement withdrew") { change_back(@checkout, retirement_id) }
  end

  should "refuse a type id another structure held after the withdrawal, though none holds it now (#815)" do
    declare_group(@checkout)
    hub = create_unit("Hub", @tribe)
    declare_group(hub, level_id: SecureRandom.uuid_v7)
    retirement_id = retire(@checkout)
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    as_tenant do
      @admin.add_level(@group, "Band", effective_on: @retired_on + 1, structure_unit_id: hub)
      @admin.remove_level(@group, effective_on: @today, structure_unit_id: hub)
    end

    assert_refused("Group was a type of Hub's structure after Checkout's structure was withdrawn, so Checkout's structure can't come back with it") do
      change_back(@checkout, retirement_id, levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id)
    end
  end

  should "bring back a type id another structure took and let go on the same day, holding it for no day (#815)" do
    declare_group(@checkout)
    hub = create_unit("Hub", @tribe)
    declare_group(hub, level_id: SecureRandom.uuid_v7)
    retirement_id = retire(@checkout)
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    as_tenant do
      @admin.add_level(@group, "Band", effective_on: @today, structure_unit_id: hub)
      @admin.remove_level(@group, effective_on: @today, structure_unit_id: hub)
    end

    reinstated = change_back(@checkout, retirement_id, levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id)
    assert_equal [ @group ], reinstated.declared_structures.fetch(@checkout).kinds.map(&:id)
  end

  should "bring back a type id another structure took before the withdrawal's day and let go on it, as History gives that no day (#815)" do
    declare_group(@checkout)
    hub = create_unit("Hub", @tribe)
    declare_group(hub, level_id: SecureRandom.uuid_v7)
    retirement_id = retire(@checkout)
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    as_tenant do
      @admin.add_level(@group, "Band", effective_on: @retired_on - 1, structure_unit_id: hub)
      @admin.remove_level(@group, effective_on: @retired_on, structure_unit_id: hub)
    end

    reinstated = change_back(@checkout, retirement_id, levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id)
    assert_equal [ @group ], reinstated.declared_structures.fetch(@checkout).kinds.map(&:id)
  end

  should "refuse a type id another structure held for a day before a later declaration of it was changed back on its own day (#815)" do
    declare_group(@checkout)
    retirement_id = retire(@checkout)
    withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    hub, lab = create_unit("Hub", @tribe), create_unit("Lab", @tribe)
    declare_group(hub, on: @today)
    declaration = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
    as_tenant { @admin.change_declaration_back(hub, kinds: {}, changed_back_id: declaration.event_id, effective_on: @today) }
    declare_group(lab, on: @retired_on + 1)
    as_tenant { @admin.withdraw_structure(lab, conversion: {}, effective_on: @today) }

    assert_refused("Group was a type of Lab's structure after Checkout's structure was withdrawn, so Checkout's structure can't come back with it") do
      change_back(@checkout, retirement_id, levels: withdrawal.data[:previous_levels], withdrawal_id: withdrawal.event_id)
    end
  end

  should "fold each type day for day as History holds it, through every change a type's holding can take (#815)" do
    hub, lab, den = create_unit("Hub", @tribe), create_unit("Lab", @tribe), create_unit("Den", @tribe)
    cell, team = Array.new(2) { SecureRandom.uuid_v7 }
    steps = {
      declare: -> { declare_group(@checkout) },
      add_kind: -> { as_tenant { @admin.add_level(team, "Team", parent_ids: [ @group ], top: false, effective_on: @start + 1, structure_unit_id: @checkout) } },
      same_day_change: -> { as_tenant { @admin.set_kind_parents(team, parent_ids: [], top: true, effective_on: @start + 1, structure_unit_id: @checkout) } },
      remove_kind: -> { as_tenant { @admin.remove_level(team, effective_on: @start + 2, structure_unit_id: @checkout) } },
      provider: -> { as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @start + 2, field: "department") } },
      later_change_back: lambda do
        declare_group(den, level_id: cell, on: @start + 3)
        declaration = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
        as_tenant { @admin.change_declaration_back(den, kinds: {}, changed_back_id: declaration.event_id, effective_on: @start + 5) }
      end,
      withdraw: -> { retire(@checkout) },
      third_structure: lambda do
        declare_group(lab, on: @retired_on + 1)
        as_tenant { @admin.withdraw_structure(lab, conversion: {}, effective_on: @today) }
      end,
      own_day_change_back: lambda do
        declare_group(hub, on: @today)
        declaration = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last
        as_tenant { @admin.change_declaration_back(hub, kinds: {}, changed_back_id: declaration.event_id, effective_on: @today) }
      end
    }

    steps.each do |name, step|
      step.call
      assert_equal held_kinds_in_history, as_tenant { OrgGraph::Repository.new.load_structure.kind_points }, "after #{name}"
    end
  end

  should "name no withdrawal when the unit had no structure of its own" do
    retire(@checkout)

    assert structure_events.last.data.key?(:withdrawal_id)
    assert_nil structure_events.last.data[:withdrawal_id]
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

  should "offer the whole change back of an empty unit's retirement in its activity" do
    cause_id = retirement_cause(@checkout)

    item = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context).items.find { it.group.cause_id == cause_id } }

    assert item.whole_cause?
    assert item.changeable?, item.refusal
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

  should "refuse a unit whose type an HRIS has supplied since its retirement" do
    solo = create_unit("Solo", @department)
    retirement_id = retire(solo)
    as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @retired_on + 1, field: "department") }

    assert_refused(supplied_since("Solo")) { change_back(solo, retirement_id) }
  end

  should "offer no change back for a unit whose type an HRIS has supplied since its retirement" do
    solo = create_unit("Solo", @department)
    retire(solo)
    cause_id = latest_cause(solo)
    as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @retired_on + 1, field: "department") }

    assert_change_back_refused(cause_id, supplied_since("Solo"))
  end

  should "check under the locks against the structure as it stands, when the handler read it before (#1116)" do
    solo = create_unit("Solo", @department)
    retire(solo)
    cause_id = latest_cause(solo)
    change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
    assert_nil as_tenant { change_back.group_refusal(cause_id) }
    as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @retired_on + 1, field: "department") }
    standing = as_tenant { OrgGraph::Repository.new.load_structure.version }

    # The write itself checks again, so a stale read shows only in what the handler's own checks see.
    checked = nil
    change_back.stub(:ensure_reversible!, ->(*, **) { checked = change_back.send(:loaded_structure).version and raise "stop" }) do
      assert_raises(RuntimeError, match: "stop") { as_tenant { change_back.change_back_group(cause_id) } }
    end
    assert_equal standing, checked
  end

  should "refuse a unit whose type an HRIS supplied after its retirement and has since handed back" do
    solo = create_unit("Solo", @department)
    retirement_id = retire(solo)
    cause_id = latest_cause(solo)
    as_tenant do
      @admin.set_level_provider(@department, "hibob", effective_on: @retired_on + 1, field: "department")
      @admin.hand_back_level(@department, effective_on: @retired_on + 2)
    end

    assert_refused(supplied_since("Solo")) { change_back(solo, retirement_id) }
    assert_change_back_refused(cause_id, supplied_since("Solo"))
  end

  should "bring back a unit whose type Espalia has supplied throughout" do
    solo = create_unit("Solo", @department)
    retirement_id = retire(solo)

    assert_not change_back(solo, retirement_id).unit(solo).retired
  end

  should "bring back a unit whose type an HRIS supplied and handed back before its retirement" do
    as_tenant do
      @admin.set_level_provider(@department, "hibob", effective_on: @start + 1, field: "department")
      @admin.hand_back_level(@department, effective_on: @start + 2)
    end
    solo = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(solo, "Solo", level_id: @department, effective_on: @start + 3) }
    retirement_id = retire(solo)

    assert_not change_back(solo, retirement_id).unit(solo).retired
  end

  should "read the type's providers past a rename, a change of rules and a handover since the retirement" do
    solo = create_unit("Solo", @department)
    retire(solo)
    as_tenant do
      @system.define_taxonomy([ { level_id: @department, name: "Division" }, { level_id: @tribe, name: "Tribe" },
                                { level_id: @squad, name: "Squad" }, { level_id: @pod, name: "Pod" } ],
                              effective_on: @retired_on + 1)
      @system.set_kind_parents(@department, parent_ids: [], top: true, effective_on: @retired_on + 1)
    end
    assert_nil supplied_since_refusal(solo)

    as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @today, field: "department") }

    assert_equal "#{HrisConfig.provider_label('hibob')} has supplied Division since Solo's retirement, so Solo can't come back",
                 supplied_since_refusal(solo)
  end

  should "find no HRIS for a type removed since the retirement, or one of a unit's own structure" do
    hub = create_unit("Hub", @tribe)
    declare_group(hub)
    crew = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(crew, "Crew", level_id: @group, parent_id: hub, effective_on: @start) }
    retire(crew)
    retire(@checkout)
    as_tenant do
      @system.remove_level(@pod, effective_on: @today)
      @system.remove_level(@squad, effective_on: @today)
    end

    assert_nil supplied_since_refusal(@checkout)
    assert_nil supplied_since_refusal(crew)
  end

  should "refuse while its parent is retired too, until that comes back first" do
    retirement_id = retire(@checkout)
    parent_retirement_id = retire(@payments, on: @today)

    assert_refused("Payments is retired too, so change its retirement back first") { change_back(@checkout, retirement_id) }
    reinstate(@payments, parent_retirement_id, on: @today)
    assert_not change_back(@checkout, retirement_id).unit(@checkout).retired
  end

  should "refuse while its parent is retired through a succession, saying the parent can't come back" do
    retirement_id = retire(@checkout)
    treasury = create_unit("Treasury", @tribe)
    as_tenant do
      @system.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ treasury ],
                                                      effective_on: @today, retire_predecessors: true)
    end

    assert_refused("Payments was retired through a succession, so it can't come back") { change_back(@checkout, retirement_id) }
  end

  should "refuse while an HRIS retired its parent, saying the parent can't come back" do
    as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @start, field: "department") }
    engineering, team = Array.new(2) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.add_level(team, "Team", parent_ids: [ @department ], top: false, effective_on: @start)
      @system.create_unit(engineering, "Engineering", level_id: @department, effective_on: @start, provider: "hibob",
                                                       external_ref: "department/dept-7")
    end
    platform = create_unit("Platform", team, parent_id: engineering)
    retirement_id = retire(platform)
    as_tenant { @system.retire_unit(engineering, effective_on: @today, provider: "hibob") }

    assert_refused("#{HrisConfig.provider_label('hibob')} retired Engineering, so it can't come back") do
      change_back(platform, retirement_id)
    end
  end

  should "refuse a type that may no longer sit beneath its parent" do
    retirement_id = retire(@checkout)
    as_tenant { @system.set_kind_parents(@squad, parent_ids: [], top: true, effective_on: @today) }

    assert_refused(/Squad can't sit under Tribe/) { change_back(@checkout, retirement_id) }
  end

  should "refuse a type removed since, saying it was removed" do
    retirement_id = retire(@checkout)
    as_tenant { @system.remove_level(@pod, effective_on: @today) }
    as_tenant { @system.remove_level(@squad, effective_on: @today) }

    assert_refused("Checkout's unit type has been removed, so Checkout can't come back") { change_back(@checkout, retirement_id) }
  end

  should "refuse on the page, as the write does, a type removed since" do
    cause_id = retirement_cause(@checkout)
    as_tenant { @system.remove_level(@pod, effective_on: @today) }
    as_tenant { @system.remove_level(@squad, effective_on: @today) }

    assert_change_back_refused(cause_id, "Checkout's unit type has been removed, so Checkout can't come back")
  end

  should "refuse a type removed since and added again with the same id, saying it was removed" do
    chapter, cause_id = chapter_retired_across_a_gap

    assert_change_back_refused(cause_id, "Chapter One's unit type has been removed, so Chapter One can't come back")
    assert as_tenant { OrgGraph::Repository.new.load_structure }.unit(chapter).retired
  end

  should "refuse on the page, as the write does, a type that may no longer sit beneath its parent" do
    cause_id = retirement_cause(@checkout)
    as_tenant { @system.set_kind_parents(@squad, parent_ids: [], top: true, effective_on: @today) }

    assert_change_back_refused(cause_id, "Squad can't sit under Tribe")
  end

  should "refuse on the page, as the write does, a type its parent's own structure has not held since" do
    cause_id = retirement_cause(@checkout)
    as_tenant do
      @admin.declare_structure(@payments, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                           conversion: {}, effective_on: @retired_on + 1)
    end

    assert_change_back_refused(cause_id, "Squad isn't a unit type of Payments's structure")
  end

  should "leave the structure as it was after the page tries the retirement's return" do
    cause_id = retirement_cause(@checkout)
    event_store = Rails.configuration.event_store
    cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 8, max_entry_bytes: 16.megabytes)
    repository = OrgGraph::Repository.new(event_store:, structure_cache: cache)
    stream = as_tenant { EventStreamNaming.org_structure_stream }
    version = event_store.read.stream(stream).count

    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context, repository:)
      event_store.stub(:publish, ->(*) { flunk "the page stored the trial" }) do
        assert_nil change_back.group_refusal(cause_id)
      end

      assert_equal version, event_store.read.stream(stream).count
      assert change_back.send(:loaded_structure).unit(@checkout).retired
      assert repository.load_structure.unit(@checkout).retired
    end
  end

  should "refuse on the page, and report, a fault in trying the retirement's return, while the write raises it" do
    cause_id = retirement_cause(@checkout)
    repository = OrgGraph::Repository.new
    faulty = lambda do
      structure = OrgGraph::Repository.new.load_structure
      structure.define_singleton_method(:change_retirement_back) { |*, **| raise NoMethodError, "a fault" }
      structure
    end

    as_tenant do
      repository.stub(:load_structure, faulty) do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context, repository:)
        assert_error_reported(NoMethodError) do
          assert_equal OrgGraph::ChangeBackHandler::NOT_NOW, change_back.group_refusal(cause_id)
        end
        assert_raises(NoMethodError, match: "a fault") { change_back.change_back_group(cause_id) }
      end
    end
  end

  should "let a database error in trying the retirement's return reach the page as itself, unreported" do
    cause_id = retirement_cause(@checkout)
    repository = OrgGraph::Repository.new
    failing = lambda do
      structure = OrgGraph::Repository.new.load_structure
      structure.define_singleton_method(:change_retirement_back) { |*, **| raise ActiveRecord::StatementInvalid, "a failed statement" }
      structure
    end

    as_tenant do
      repository.stub(:load_structure, failing) do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context, repository:)
        assert_no_error_reported do
          assert_raises(ActiveRecord::StatementInvalid, match: "a failed statement") { change_back.group_refusal(cause_id) }
        end
      end
    end
  end

  should "refuse on the page, and report, a retirement whose withdrawal can't be read, while the write raises it" do
    cause_id = retirement_cause(@checkout)

    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      change_back.define_singleton_method(:recorded_withdrawal) { |*| raise RubyEventStore::EventNotFound, "gone" }
      assert_error_reported(RubyEventStore::EventNotFound) do
        assert_equal OrgGraph::ChangeBackHandler::NOT_NOW, change_back.group_refusal(cause_id)
      end
      assert_raises(RubyEventStore::EventNotFound) { change_back.change_back_group(cause_id) }
    end
  end

  should "refuse on the page, and report, a retirement whose unit the structure can't find, while the write raises it" do
    cause_id = retirement_cause(@checkout)
    repository = OrgGraph::Repository.new
    missing = lambda do
      structure = OrgGraph::Repository.new.load_structure
      structure.define_singleton_method(:supplied_since_retirement_refusal) { |*| raise KeyError, "no unit" }
      structure
    end

    as_tenant do
      repository.stub(:load_structure, missing) do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context, repository:)
        assert_error_reported(KeyError) do
          assert_equal OrgGraph::ChangeBackHandler::NOT_NOW, change_back.group_refusal(cause_id)
        end
        assert_raises(KeyError, match: "no unit") { change_back.change_back_group(cause_id) }
      end
    end
  end

  should "let any other fault in reading a retirement's withdrawal reach the page as itself" do
    cause_id = retirement_cause(@checkout)
    narrower = Class.new(KeyError)

    [ narrower, NoMethodError ].each do |fault|
      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        change_back.define_singleton_method(:recorded_withdrawal) { |*| raise fault, "a fault" }
        assert_no_error_reported do
          assert_raises(fault, match: "a fault") { change_back.group_refusal(cause_id) }
        end
      end
    end
  end

  should "refuse a type its parent's own structure has not held since" do
    retirement_id = retire(@checkout)
    as_tenant do
      @admin.declare_structure(@payments, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                           conversion: {}, effective_on: @retired_on + 1)
    end

    assert_refused("Squad isn't a unit type of Payments's structure") { change_back(@checkout, retirement_id) }
  end

  should "refuse a type the structure its parent has moved into doesn't hold" do
    retirement_id = retire(@checkout)
    host = create_unit("Host", @department)
    area = SecureRandom.uuid_v7
    as_tenant do
      @admin.declare_structure(host, levels: [ { level_id: area, name: "Area", parent_level_ids: [], top: true } ],
                                     conversion: {}, effective_on: @start)
      @admin.move_unit(@payments, host, effective_on: @retired_on + 1, conversion: { @tribe => area, @squad => area })
    end

    assert_refused("Squad isn't a unit type of Host's structure") { change_back(@checkout, retirement_id) }
  end

  should "refuse any date but the retirement's own" do
    retirement_id = retire(@checkout)

    assert_refused("A retirement changes back on its own date, #{@retired_on.iso8601}") do
      change_back(@checkout, retirement_id, on: @today)
    end
  end

  context "changing a retirement back from the unit's activity" do
    setup do
      @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      @ada, @grace = as_tenant { create_list(:person, 2, tenant: @tenant) }
      as_tenant do
        [ @ada, @grace ].each do |person|
          @people.record_person(person.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed")
          @people.set_membership(person.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
        end
      end
    end

    should "refuse while the unit activity is rebuilt, writing nothing" do
      cause_id = retirement_cause(@checkout)
      retirement = as_tenant { OrgUnitActivity.caused_by(cause_id).find_by!(event_type: "UnitRetired") }
      handler = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      rebuilding = ProjectionVersion::Rebuilding.new.message
      events = -> { Rails.configuration.event_store.read.count }
      written = events.call

      while_rebuilding(@tenant, OrgGraph::Projections::UnitActivity) do
        as_tenant { OrgUnitActivity.create!(retirement.attributes.except("id")) }

        assert_equal rebuilding, as_tenant { handler.refusal(retirement) }
        assert_equal rebuilding, as_tenant { handler.group_refusal(cause_id) }
        assert_raises(ProjectionVersion::Rebuilding, match: rebuilding) { as_tenant { handler.change_back(retirement) } }
        assert_raises(ProjectionVersion::Rebuilding, match: rebuilding) { as_tenant { handler.change_back_group(cause_id) } }
      end

      assert_equal written, events.call
      assert as_tenant { OrgGraph::Repository.new.load_structure }.unit(@checkout).retired
      assert_empty as_tenant { OrgMembership.where(unit_id: @checkout) }
    end

    should "bring back the unit, the structure it withdrew and every member, as one change" do
      as_tenant do
        @admin.declare_structure(@checkout, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                             conversion: {}, effective_on: @start)
      end
      cause_id = retirement_cause(@checkout)
      parts = as_tenant { OrgUnitActivity.caused_by(cause_id).to_a }
      withdrawal = structure_events.of_type([ OrgGraph::Events::TaxonomyDefined ]).last

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_equal [ @group ], structure.declared_structures.fetch(@checkout).kinds.map(&:id)
      assert_equal [ 0.5, 0.5 ], as_tenant { OrgMembership.where(unit_id: @checkout).order(:person_id).pluck(:allocation).map(&:to_f) }
      as_tenant do
        assert OrgUnitActivity.caused_by(cause_id).all?(&:changed_back?)
        assert OrgUnitActivity.find_by!(event_id: withdrawal.event_id).changed_back?
        assert_equal 1, OrgUnitActivity.where(changes_back_id: parts.map(&:event_id)).distinct.count(:cause_id)
      end
    end

    should "change a retirement back without a member since marked as left, keeping their membership ended" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)

      assert_left_out(cause_id, @ada)
      assert_equal [ @grace.id ], as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id) }

      retirement = as_tenant { checkout_feed.items.find { it.group.cause_id == cause_id } }
      assert retirement.parts.all? { it.entry.changed_back? }, "nothing in the retirement offers to change back one entry at a time"
      ada_end = retirement.parts.find { it.entry.event_type == "MembershipEnded" && it.entry.person_id == @ada.id }
      assert_equal "Removed #{@ada.name}, who stayed out when the unit came back", ada_end.description
    end

    should "judge on each unit's page, as the write does, whether that unit comes back empty when one request retired two" do
      dot = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(dot.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed")
        @people.set_membership(dot.id, @payments, provider: "espalia", effective_on: @start.iso8601, allocation: 1.0)
        retiring = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        retiring.retire_unit(@checkout, effective_on: @retired_on)
        retiring.retire_unit(@payments, effective_on: @retired_on)
      end
      [ @ada, @grace ].each { mark_left(it, on: @retired_on + 1) }

      payments, checkout = as_tenant do
        [ @payments, @checkout ].map { |id| OrgGraph::ActivityFeed.new(unit: OrgUnit.find(id), actor: @admin_context).items.find { it.group.cause_id == "plan-apply" } }
      end
      payments_note = OrgGraph::ActivityFeed.left_out_note(payments)
      assert [ @ada, @grace ].all? { payments_note.include?(it.name) }, "the button changes back Checkout too, so its page names who Checkout loses"
      assert_not payments.comes_back_empty?
      assert_no_match(/come back empty/, payments_note)
      assert checkout.comes_back_empty?
      assert_match(/\AThe unit will come back empty: /, OrgGraph::ActivityFeed.left_out_note(checkout))

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
      returned_none = as_tenant { OrgUnitActivity.where(event_type: "UnitReinstated", unit_id: [ @payments, @checkout ]).to_h { [ it.unit_id, it.after["returned_none"].present? ] } }
      assert_equal({ @payments => false, @checkout => true }, returned_none)
    end

    should "not call a unit empty when the same request moved a member out that the change back moves back in" do
      as_tenant do
        OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                .move_membership(@grace.id, @checkout, @payments, effective_on: @retired_on)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply").retire_unit(@checkout, effective_on: @retired_on)
      end
      mark_left(@ada, on: @retired_on + 1)

      checkout = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context).items.find { it.group.cause_id == "plan-apply" } }
      assert_not checkout.comes_back_empty?

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
      assert_equal [ @grace.id ], as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id) }
      assert_not reinstatement.data[:returned_none]
    end

    context "when the same request also changed a left-out member on the unit" do
      setup do
        @lab = create_unit("Lab", @tribe)
        @lin = as_tenant { create(:person, tenant: @tenant) }
        as_tenant do
          @people.record_person(@lin.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed")
          @people.set_membership(@lin.id, @lab, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
        end
      end

      should "leave their new terms alone" do
        in_plan { it.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: @retired_on.iso8601, allocation: 0.25) }

        assert_left_out_of_every_part
      end

      should "leave a membership the request gave them alone" do
        in_plan { it.set_membership(@lin.id, @checkout, provider: "espalia", effective_on: @retired_on.iso8601, allocation: 0.5) }

        assert_left_out_of_every_part(@lin)
      end

      should "leave a move into the unit alone" do
        in_plan { it.move_membership(@lin.id, @lab, @checkout, effective_on: @retired_on.iso8601) }

        assert_left_out_of_every_part(@lin)
      end

      should "leave an owner the request removed off the unit" do
        as_tenant { @system.add_unit_owner(@checkout, @ada.id, effective_on: @start) }
        as_tenant { OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply").remove_unit_owner(@checkout, @ada.id, effective_on: @retired_on) }

        assert_left_out_of_every_part
        assert_not as_tenant { OrgGraph::Repository.new.load_structure.unit(@checkout).owner_ids.include?(@ada.id) }
      end

      should "still refuse a membership the request ended itself before the retirement" do
        in_plan { it.end_membership(@ada.id, @checkout, provider: "espalia", effective_on: @retired_on.iso8601) }
        as_tenant { OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply").retire_unit(@checkout, effective_on: @retired_on) }
        mark_left(@ada, on: @retired_on + 1)

        assert_change_back_refused("plan-apply", "Someone this change took out of Checkout isn't known to have been employed on every day since, " \
                                                 "so the retirement can't be changed back")
      end
    end

    should "tell an MCP caller who the change back left out, by name" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)

      result = as_tenant { Operations::OrgGraph::ChangeBackGroup.call(context: @admin_context, params: { cause_id: }) }

      assert_equal [ { person_id: @ada.id, name: @ada.name } ], result[:left_out]
    end

    should "tell a reader who can't change things back only how many stayed out, naming nobody as away since" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      feed = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: member_context(@grace)) }
      descriptions = as_tenant { feed.items.flat_map { it.parts.map(&:description) } }
      assert_includes descriptions, "Brought the unit back without one member"
      assert_includes descriptions, "Removed #{@ada.name}"
      assert descriptions.none? { it.include?("every day since") || it.include?("stayed out") }, descriptions.inspect
      parts = as_tenant { feed.items.flat_map(&:parts) }
      assert parts.none?(&:stayed_out), "the MCP part flag stays hidden from them too"
      assert parts.any?(&:left_in_place), "the removal still reads as standing, so MCP reports it as not changed back"
    end

    should "name who the change back will leave out, and then who it left, a forgotten person only as a former member" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)
      as_tenant { @ada.update!(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }

      item = as_tenant { checkout_feed.items.find { it.group.cause_id == cause_id } }
      assert_equal "A former member will stay out, as they weren't here on every day since.", as_tenant { OrgGraph::ActivityFeed.left_out_note(item) }
      assert_not item.comes_back_empty?

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }
      reinstated = as_tenant { checkout_feed.items.flat_map(&:parts).find { it.entry.event_type == "UnitReinstated" } }
      assert_equal "Brought the unit back without a former member, who wasn't here on every day since", reinstated.description
    end

    should "bring a retirement back empty when every member it took out has left since" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)
      mark_left(@grace, on: @retired_on + 1)

      item = as_tenant { checkout_feed.items.find { it.group.cause_id == cause_id } }
      assert item.comes_back_empty?
      assert_match(/\AThe unit will come back empty: .+ and .+ will stay out, as they weren't here on every day since\.\z/,
                   as_tenant { OrgGraph::ActivityFeed.left_out_note(item) })

      assert_left_out(cause_id, @ada, @grace)
      assert_empty as_tenant { OrgMembership.where(unit_id: @checkout) }
      assert reinstatement.data[:returned_none]
    end

    should "leave out whoever the check under the locks finds has left, though the page read them as employed" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal(cause_id)
        assert_empty change_back.left_out(cause_id)

        mark_left(@ada, on: @retired_on + 1)

        assert_empty change_back.left_out(cause_id), "the page's read answers once"
        part = OrgUnitActivity.find_by!(cause_id:, event_type: "MembershipEnded", person_id: @ada.id)
        assert_raises(RuntimeError, match: OrgGraph::ChangeBackHandler::WHOLE_RETIREMENT) { change_back.change_back(part) }
        change_back.change_back_group(cause_id)
      end

      assert_equal [ @ada.id ], reinstatement.data[:left_out_ids]
      assert_equal [ @grace.id ], as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id) }
    end

    should "read each member's statuses once for the retirement on its unit's page" do
      others = as_tenant { create_list(:person, 3, tenant: @tenant) }
      as_tenant do
        others.each do |person|
          @people.record_person(person.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed")
          @people.set_membership(person.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
        end
      end
      cause_id = retirement_cause(@checkout)
      reads = []
      repository = counting_statuses { |person_id| reads << person_id }

      item = as_tenant do
        OrgGraph::Repository.stub(:new, repository) { checkout_feed.items.find { it.group.cause_id == cause_id } }
      end

      assert_equal 5, item.parts.count { it.entry.event_type == "MembershipEnded" }
      assert item.changeable?, item.refusal
      assert_equal [ @ada, @grace, *others ].map(&:id).sort, reads.sort,
                   "each member read once for the parts, however many, and the group"
    end

    should "read the retirement's refusals inside its page's snapshot" do
      cause_id = retirement_cause(@checkout)
      inside = false
      isolations = []
      snapshot = lambda do |**options, &block|
        isolations << options[:isolation]
        inside = true
        block.call
      ensure
        inside = false
      end
      reads = []
      repository = counting_statuses { reads << inside }
      outside = []
      watch = ->(*, payload) { outside << payload[:sql] if !inside && payload[:sql].include?("org_unit_activities") }

      item = as_tenant do
        ActiveSupport::Notifications.subscribed(watch, "sql.active_record") do
          OrgUnitActivity.connection.stub(:transaction_open?, false) do
            OrgUnitActivity.stub(:transaction, snapshot) do
              OrgGraph::Repository.stub(:new, repository) { checkout_feed.items.find { it.group.cause_id == cause_id } }
            end
          end
        end
      end

      assert item.whole_cause?
      assert_equal [ :repeatable_read ], isolations
      assert_equal [ true ] * 2, reads, "each member's statuses are read in the snapshot"
      assert_empty outside, "every activity read runs in the snapshot"
    end

    should "read the retirement's withdrawal again after its page's snapshot fails to commit" do
      declare_group(@checkout)
      cause_id = retirement_cause(@checkout)
      withdrawals = []
      build = OrgGraph::ChangeBackHandler.method(:new)
      counting = lambda do |**options|
        build.call(**options).tap do |handler|
          read = handler.method(:recorded_withdrawal)
          handler.define_singleton_method(:recorded_withdrawal) do |retirement|
            withdrawals << retirement.event_id
            read.call(retirement)
          end
        end
      end
      failing_commit = lambda do |**, &block|
        block.call
        raise ActiveRecord::ConnectionFailed, "commit failed"
      end

      as_tenant do
        OrgGraph::ChangeBackHandler.stub(:new, counting) do
          feed = checkout_feed
          OrgUnitActivity.connection.stub(:transaction_open?, false) do
            OrgUnitActivity.stub(:transaction, failing_commit) { assert_raises(ActiveRecord::ConnectionFailed) { feed.items } }
          end
          assert_equal [ latest_retirement_id ], withdrawals
          withdrawals.clear

          assert feed.items.find { it.group.cause_id == cause_id }.changeable?
          assert_equal [ latest_retirement_id ], withdrawals, "the retry keeps nothing the failed snapshot read"
        end
      end
    end

    should "change a retirement back without a member who has left since, even once they have returned, as they were away in between" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on)
      as_tenant { marking.mark_returned(@ada.id, effective_on: @today) }

      assert_left_out(cause_id, @ada)
      assert_empty as_tenant { OrgMembership.where(unit_id: @checkout, person_id: @ada.id) }
    end

    should "name the HRIS that supplies a retirement, not the member it took out who has left since (#784)" do
      lab = SecureRandom.uuid_v7
      as_tenant do
        @admin.set_level_provider(@department, "hibob", effective_on: @start, field: "department")
        @system.create_unit(lab, "Lab", level_id: @department, provider: "hibob", external_ref: "dept-9", effective_on: @start)
        @ada.update_columns(external_id: "ada-7", hris_source: "hibob")
        @people.set_membership(@ada.id, lab, provider: "hibob", effective_on: (@start + 1).iso8601, allocation: 0.5)
        @system.retire_unit(lab, provider: "hibob", effective_on: @retired_on)
      end
      cause_id = latest_cause(lab)
      mark_left(@ada, on: @retired_on + 1)

      assert_change_back_refused(cause_id, "#{HrisConfig.provider_label('hibob')} supplies a former member's membership; change it there")
    end

    should "change a retirement back without a member who was away since, even when a sync later dates a leaving before it" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)
      as_tenant do
        marking.mark_returned(@ada.id, effective_on: @today)
        append_leaving_only_older_streams_hold(@ada.id, effective_on: (@start + 1).iso8601)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: @today.iso8601)
      end
      assert_equal @start + 1, as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }.left_on

      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member who was away across it, once a sync dates their leaving before it" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: (@start + 1).iso8601)
        marking.mark_returned(@ada.id, effective_on: @today)
      end
      assert_equal @start + 1, as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }.left_on

      assert_left_out(cause_id, @ada)
    end

    should "refuse a later return for a member, first recorded as left with no date, whose membership the retirement ended" do
      lin = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(lin.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "left")
        @people.return_to_work(lin.id, provider: "espalia", effective_on: (@start + 1).iso8601)
        @people.set_membership(lin.id, @checkout, provider: "espalia", effective_on: (@start + 1).iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)

      error = assert_raises(RuntimeError) do
        as_tenant { @people.return_to_work(lin.id, provider: "espalia", effective_on: @today.iso8601) }
      end

      assert_equal "Can't move the return to #{@today.iso8601}: a membership on #{(@start + 1).iso8601} was recorded under the return it replaces, so the latest return date is #{(@start + 1).iso8601}",
                   error.message
      assert_equal [ [ @start, "left" ], [ @start + 1, "employed" ] ], as_tenant { OrgGraph::Repository.new.employment_timeline(lin.id) }
      assert_brought_back(cause_id, lin)
    end

    should "bring back a member who was away only within their membership, returning the day after the retirement" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on - 2)
      as_tenant { marking.mark_returned(@ada.id, effective_on: @retired_on + 1) }

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member who left on the retirement's date and returned the next day, as no day was lost" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on)
      as_tenant { marking.mark_returned(@ada.id, effective_on: @retired_on + 1) }

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member who left the day after the retirement and returned the same day, as no day was lost" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on + 1)
      as_tenant { marking.mark_returned(@ada.id, effective_on: @retired_on + 1) }

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member whose return is dated before a leaving that comes after the retirement, as it cancels the leaving" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @ada.update_columns(external_id: "ada-7", hris_source: "hibob")
        @system.set_fact_provider("employment_status", "hibob", effective_on: @start)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "left", left_on: @today + 5)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "employed")
      end

      assert_equal [ [ @today, "employed" ] ], as_tenant { OrgGraph::Repository.new.employment_timeline(@ada.id).last(1) }
      assert_brought_back(cause_id)
    end

    should "bring back a member whose return is dated on the day of a leaving that comes after the retirement, as it cancels the leaving" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @ada.update_columns(external_id: "ada-7", hris_source: "hibob")
        @system.set_fact_provider("employment_status", "hibob", effective_on: @start)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "left", left_on: @today)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "employed")
      end

      assert_equal [ [ @today, "employed" ] ], as_tenant { OrgGraph::Repository.new.employment_timeline(@ada.id).last(1) }
      assert_brought_back(cause_id)
    end

    should "bring back a member whose return dated before a leaving was followed by a later leaving and return before the retirement" do
      as_tenant do
        @ada.update_columns(external_id: "ada-7", hris_source: "hibob")
        @system.set_fact_provider("employment_status", "hibob", effective_on: @start)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 3, employment_status: "left", left_on: @start + 5)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 3, employment_status: "employed")
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 6, employment_status: "left", left_on: @start + 6)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 7, employment_status: "employed")
        @people.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: (@start + 7).iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)

      assert_equal [ [ @start, "employed" ], [ @start + 3, "employed" ], [ @start + 7, "employed" ] ],
                   as_tenant { OrgGraph::Repository.new.employment_timeline(@ada.id) }
      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal(cause_id)
        change_back.change_back_group(cause_id)
      end
      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member recorded as left without a leaving date after the retirement, with a return dated before it" do
      lin = as_tenant { create(:person, tenant: @tenant) }
      @tenant.update_columns(org_graph_people_projected_at: Time.current)
      as_tenant do
        @people.record_person(lin.id, provider: "espalia", effective_on: @today.iso8601, employment_status: "left")
        marking.mark_returned(lin.id, effective_on: @retired_on - 1)
        @people.set_membership(lin.id, @checkout, provider: "espalia", effective_on: (@retired_on - 1).iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)

      assert_equal [ [ @retired_on - 1, "employed" ] ], as_tenant { OrgGraph::Repository.new.employment_timeline(lin.id) }
      assert_brought_back(cause_id, lin)
    end

    should "change a retirement back without a member whose return dated before a leaving was followed by a later leaving still open" do
      cause_id = reversed_pair_then_leaving

      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member whose return dated before a leaving was followed by a later leaving that ended after it" do
      cause_id = reversed_pair_then_leaving
      as_tenant { @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "employed") }

      assert_equal [ @today, "employed" ], as_tenant { OrgGraph::Repository.new.employment_timeline(@ada.id).last }
      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member who returned two days after it, as they were away the day after" do
      cause_id = retirement_cause(@checkout)
      mark_left(@ada, on: @retired_on - 2)
      as_tenant { marking.mark_returned(@ada.id, effective_on: @retired_on + 2) }

      assert_left_out(cause_id, @ada)
    end

    should "bring back a member whose return falls on the retirement's date" do
      mark_left(@ada, on: @start + 2)
      as_tenant do
        marking.mark_returned(@ada.id, effective_on: @retired_on)
        @people.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: @retired_on.iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member who left and returned before the retirement" do
      mark_left(@ada, on: @start + 2)
      as_tenant do
        marking.mark_returned(@ada.id, effective_on: @start + 4)
        @people.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: (@start + 4).iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member whose leaving, recorded later with an earlier date, replaced an absence after the retirement" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: @retired_on)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: @retired_on + 2)
        append_leaving_only_older_streams_hold(@ada.id, effective_on: @retired_on - 2)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: @retired_on + 1)
      end

      assert_equal [ [ @start, "employed" ], [ @retired_on - 1, "left" ], [ @retired_on + 1, "employed" ] ],
                   as_tenant { OrgGraph::Repository.new.employment_timeline(@ada.id) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "change a retirement back without a member whose absence after it came after an earlier leaving and return" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: @retired_on - 3)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: @retired_on - 1)
        @people.leave(@ada.id, provider: "espalia", effective_on: @retired_on)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: @retired_on + 2)
      end

      assert_equal [ [ @retired_on + 1, "left" ], [ @retired_on + 2, "employed" ] ],
                   as_tenant { OrgGraph::Repository.new.employment_timeline(@ada.id).last(2) }
      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member whose start was corrected to after their return, as they were away the day after" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on - 1, employment_status: "left", left_on: @retired_on - 1)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on + 1, employment_status: "employed")
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on + 2, employment_status: "employed", started_on: @retired_on + 2)
      end

      assert_equal [ @retired_on + 2 ], start_corrections(@ada)
      assert_left_out(cause_id, @ada)
    end

    should "bring back a member who returned the day after the retirement" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on - 1, employment_status: "left", left_on: @retired_on - 1)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on + 1, employment_status: "employed")
      end

      assert_empty start_corrections(@ada)
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }
      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member whose return the day after the retirement carried its own start date" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on - 1, employment_status: "left", left_on: @retired_on - 1)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on + 1, employment_status: "employed", started_on: @retired_on + 1)
      end

      assert_equal [ @retired_on + 1 ], start_corrections(@ada)
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }
      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member whose start was corrected to later than a return, both before the retirement" do
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 1, employment_status: "left", left_on: @start + 1)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 3, employment_status: "employed")
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 4, employment_status: "employed", started_on: @start + 4)
        @people.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: (@start + 6).iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)

      assert_equal [ @start + 4 ], start_corrections(@ada)
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }
      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "change a retirement back without a member whose start was corrected while they were still away" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on - 1, employment_status: "left", left_on: @retired_on - 1)
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date(@retired_on + 1, provider: "hibob", today: @retired_on + 1) }
      end

      assert_equal [ @retired_on + 1 ], start_corrections(@ada)
      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member whose start was corrected past the day after it, even after a later leaving and return" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on - 1, employment_status: "left", left_on: @retired_on - 1)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on + 1, employment_status: "employed")
        start_ahead(@ada, @retired_on + 5)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "left", left_on: @retired_on + 10)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @retired_on + 11, employment_status: "employed")
      end

      assert_equal [ @retired_on + 5 ], start_corrections(@ada)
      assert_left_out(cause_id, @ada)
    end

    should "bring back a member whose start was corrected to the day after the retirement" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "employed", started_on: @retired_on + 1)
      end

      assert_equal [ @retired_on + 1 ], start_corrections(@ada)
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }
      assert_equal [ @ada.id, @grace.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "change a retirement back without a member whose start was corrected to two days after it" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "employed", started_on: @retired_on + 2)
      end

      assert_equal [ @retired_on + 2 ], start_corrections(@ada)
      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member who left on the sync's date, before a start held past it" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        start_ahead(@ada, @retired_on + 5)
        @people.sync_person(@ada.id, provider: "hibob", effective_on: @today, employment_status: "left", left_on: @retired_on + 3)
      end

      assert_equal [ [ @today + 1, "left" ] ],
        as_tenant { OrgGraph::Projections::History.employment_status(Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).to_a) }
      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member whose start was corrected past the day after it, with no leaving" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        on_hibob(@ada)
        start_ahead(@ada, @retired_on + 5)
      end

      assert_equal [ @retired_on + 5 ], start_corrections(@ada)
      assert_left_out(cause_id, @ada)
    end

    should "change a retirement back without a member who was placed before starting and joined two days after it" do
      hire = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(hire.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "pending")
        @people.set_membership(hire.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)
      as_tenant { @people.join(hire.id, provider: "espalia", effective_on: @retired_on + 2) }

      assert_left_out(cause_id, hire)
    end

    should "bring back a member who was placed before starting and joined the day after the retirement" do
      hire = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(hire.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "pending")
        @people.set_membership(hire.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)
      as_tenant { @people.join(hire.id, provider: "espalia", effective_on: @retired_on + 1) }

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id, hire.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "bring back a member who was placed before starting, joined after the retirement and had their start corrected to before it" do
      hire = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(hire.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "pending")
        @people.set_membership(hire.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @people.join(hire.id, provider: "espalia", effective_on: @retired_on + 5)
        OrgGraph::Repository.new.with_person(hire.id) { it.change_start_date(@start, provider: "espalia", today: @start) }
      end

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      assert_equal [ @ada.id, @grace.id, hire.id ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
    end

    should "change a retirement back without a member who was first recorded as employed with a start two days after it" do
      hire = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(hire.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed",
                                       started_on: (@retired_on + 2).iso8601)
        @people.set_membership(hire.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
      end

      assert_left_out(retirement_cause(@checkout), hire)
    end

    should "change a retirement back without a member whose record gives no date for their employment" do
      lin = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        event = OrgGraph::Events::PersonRecorded.new(data: { person_id: lin.id, employment_status: "employed" },
                                                     metadata: { tenant_id: @tenant.id })
        Rails.configuration.event_store.append(event, stream_name: EventStreamNaming.person_stream(lin.id))
        @people.set_membership(lin.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
      end

      assert_left_out(retirement_cause(@checkout), lin)
    end

    should "change a retirement back without a member whose record gives no date for a leaving they returned from" do
      lin = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        event = OrgGraph::Events::PersonRecorded.new(data: { person_id: lin.id, employment_status: "left" },
                                                     metadata: { tenant_id: @tenant.id })
        Rails.configuration.event_store.append(event, stream_name: EventStreamNaming.person_stream(lin.id))
        @people.return_to_work(lin.id, provider: "espalia", effective_on: @start.iso8601)
        @people.set_membership(lin.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
      end

      assert_left_out(retirement_cause(@checkout), lin)
    end

    should "change a retirement back without a member whose record gives no date for a leaving after a dated start" do
      lin = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        record = lambda do |data|
          event = OrgGraph::Events::PersonRecorded.new(data: { person_id: lin.id, **data }, metadata: { tenant_id: @tenant.id })
          Rails.configuration.event_store.append(event, stream_name: EventStreamNaming.person_stream(lin.id))
        end
        record.(employment_status: "employed", started_on: @start.iso8601, effective_on: @start.iso8601)
        @people.set_membership(lin.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
        record.(employment_status: "left")
      end

      assert_equal [ [ nil, "left" ], [ @start, "employed" ] ], as_tenant { OrgGraph::Repository.new.employment_timeline(lin.id) }
      assert_left_out(retirement_cause(@checkout), lin)
    end

    should "refuse a retirement whose member's membership the retirement left open" do
      without_the_retire_handler { as_tenant { @admin.retire_unit(@checkout, effective_on: @retired_on) } }
      cause_id = latest_cause(@checkout)
      assert_equal 2, as_tenant { OrgMembership.where(unit_id: @checkout).count }

      assert_change_back_refused(cause_id, "Someone is still a member of Checkout from before its retirement, " \
                                           "so the retirement can't be changed back")
      assert as_tenant { OrgUnit.find(@checkout).retired_on }

      OrgGraph::StrandedMemberships.new(@tenant).close!
      assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal(cause_id) }
    end

    should "bring back a member whose corrected return cancelled their leaving, and whose next return lands as the next leaving takes effect" do
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @people.leave(@ada.id, provider: "espalia", effective_on: (@retired_on + 5).iso8601)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: (@retired_on + 7).iso8601)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: (@retired_on + 1).iso8601)
        @people.leave(@ada.id, provider: "espalia", effective_on: (@retired_on + 9).iso8601)
        @people.return_to_work(@ada.id, provider: "espalia", effective_on: (@retired_on + 10).iso8601)
      end

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }
      assert_includes as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id) }, @ada.id
    end

    should "change a retirement back without a member who was placed before starting, then left and came back later than the day after it" do
      hire = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(hire.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "pending")
        @people.set_membership(hire.id, @checkout, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @people.leave(hire.id, provider: "espalia", effective_on: (@retired_on + 1).iso8601)
        @people.return_to_work(hire.id, provider: "espalia", effective_on: (@retired_on + 2).iso8601)
      end

      assert_left_out(cause_id, hire)
    end

    should "change a retirement back without a member who was waiting to start, left, and came back on dates either side of their record" do
      hire = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(hire.id, provider: "espalia", effective_on: (@retired_on - 1).iso8601, employment_status: "pending")
        @people.set_membership(hire.id, @checkout, provider: "espalia", effective_on: (@retired_on - 1).iso8601, allocation: 0.5)
      end
      cause_id = retirement_cause(@checkout)
      as_tenant do
        @people.leave(hire.id, provider: "espalia", effective_on: (@retired_on + 5).iso8601)
        @people.return_to_work(hire.id, provider: "espalia", effective_on: (@retired_on - 5).iso8601)
        @people.return_to_work(hire.id, provider: "espalia", effective_on: (@retired_on + 6).iso8601)
      end

      assert_left_out(cause_id, hire)
    end

    should "name the change, not the retirement, for someone it took out of a unit that stayed live and who has since left" do
      platform = create_unit("Platform", @tribe)
      lin = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @people.record_person(lin.id, provider: "espalia", effective_on: @start.iso8601, employment_status: "employed")
        @people.set_membership(lin.id, platform, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
        OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                .end_membership(lin.id, platform, provider: "espalia", effective_on: @retired_on.iso8601)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                         .retire_unit(@checkout, effective_on: @retired_on)
      end
      mark_left(lin, on: @retired_on + 1)

      assert_change_back_refused("plan-apply", "Someone this change took out of Platform isn't known to have been employed on every day since, so the retirement can't be changed back")
    end

    should "leave a structure withdrawn by a change of its own just before the retirement" do
      declare_group(@checkout)
      as_tenant { @admin.withdraw_structure(@checkout, conversion: {}, effective_on: @retired_on) }
      cause_id = retirement_cause(@checkout)

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_not structure.declared_structures.key?(@checkout)
    end

    should "refuse a retirement written before retirements named their structure, even when it withdrew that structure itself" do
      declare_group(@checkout)
      cause_id = SecureRandom.uuid_v7
      unlinked do
        as_tenant { OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:).retire_unit(@checkout, effective_on: @retired_on) }
      end
      assert_not structure_events.last.data.key?(:withdrawal_id)

      assert_change_back_refused(cause_id, "Checkout's structure can't be matched to its retirement, so the retirement can't be changed back")
    end

    should "name the HRIS that supplies a retirement written before retirements named their structure (#784)" do
      lab = SecureRandom.uuid_v7
      as_tenant do
        @admin.set_level_provider(@department, "hibob", effective_on: @start, field: "department")
        @system.create_unit(lab, "Lab", level_id: @department, provider: "hibob", external_ref: "dept-9", effective_on: @start)
      end
      declare_group(lab)
      sync = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: SecureRandom.uuid_v7)
      unlinked { as_tenant { sync.retire_unit(lab, provider: "hibob", effective_on: @retired_on) } }

      assert_change_back_refused(latest_cause(lab), "#{HrisConfig.provider_label('hibob')} supplies this; change it there")
    end

    should "refuse a retirement written before retirements named their structure, when its request withdrew the structure on the same date" do
      declare_group(@checkout)
      cause_id = SecureRandom.uuid_v7
      unlinked do
        as_tenant do
          handler = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:)
          handler.withdraw_structure(@checkout, conversion: {}, effective_on: @retired_on)
          handler.retire_unit(@checkout, effective_on: @retired_on)
        end
      end

      assert_change_back_refused(cause_id, "Checkout's structure can't be matched to its retirement, so the retirement can't be changed back")
    end

    should "refuse a retirement written before retirements named their structure, when the withdrawal before it came from elsewhere" do
      declare_group(@checkout)
      unlinked { as_tenant { @admin.retire_unit(@checkout, effective_on: @retired_on) } }

      assert_change_back_refused(latest_cause(@checkout),
                                 "Checkout's structure can't be matched to its retirement, so the retirement can't be changed back")
    end

    should "refuse a retirement written before retirements named their structure, when its request withdrew the structure on another date" do
      declare_group(@checkout)
      cause_id = SecureRandom.uuid_v7
      unlinked do
        as_tenant do
          handler = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:)
          handler.withdraw_structure(@checkout, conversion: {}, effective_on: @retired_on - 3)
          handler.retire_unit(@checkout, effective_on: @retired_on)
        end
      end

      assert_change_back_refused(cause_id, "Checkout's structure can't be matched to its retirement, so the retirement can't be changed back")
    end

    should "change back a retirement written before retirements named their structure, when its unit had none of its own" do
      cause_id = SecureRandom.uuid_v7
      unlinked do
        as_tenant { OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:).retire_unit(@checkout, effective_on: @retired_on) }
      end
      assert_not structure_events.last.data.key?(:withdrawal_id)

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal(cause_id)
        change_back.change_back_group(cause_id)
      end

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_not structure.declared_structures.key?(@checkout)
    end

    should "bring back a parent before the child retired with it" do
      cause_id = SecureRandom.uuid_v7
      as_tenant do
        retiring = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:)
        retiring.retire_unit(@checkout, effective_on: @retired_on)
        retiring.retire_unit(@payments, effective_on: @retired_on)
      end

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@payments).retired
      assert_not structure.unit(@checkout).retired
    end

    should "bring back a parent whose structure it withdrew with a unit retired beneath it" do
      as_tenant do
        @admin.declare_structure(@payments, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => @group }, effective_on: @start)
      end
      cause_id = SecureRandom.uuid_v7
      as_tenant do
        retiring = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:)
        retiring.retire_unit(@checkout, effective_on: @retired_on)
        retiring.retire_unit(@payments, effective_on: @retired_on)
      end

      assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal(cause_id) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@payments).retired
      assert_not structure.unit(@checkout).retired
      assert structure.declared_structures.key?(@payments)
      assert_equal [ @payments, @group ], [ structure.unit(@checkout).parent_id, structure.unit(@checkout).level_id ]
    end

    should "refuse a parent whose structure it withdrew over a unit another request retired the same day" do
      as_tenant do
        @admin.declare_structure(@payments, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => @group }, effective_on: @start)
      end
      cause_id = SecureRandom.uuid_v7
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: SecureRandom.uuid_v7)
                                         .retire_unit(@checkout, effective_on: @retired_on)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:).retire_unit(@payments, effective_on: @retired_on)
      end

      assert_refused_whole cause_id, "Checkout is retired, so change its retirement back first"
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert [ @payments, @checkout ].all? { structure.unit(it).retired }
    end

    should "bring back a parent whose structure it withdrew over a unit retired with it, without a member who has left since" do
      as_tenant do
        @admin.declare_structure(@payments, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => @group }, effective_on: @start)
      end
      cause_id = SecureRandom.uuid_v7
      as_tenant do
        retiring = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:)
        retiring.retire_unit(@checkout, effective_on: @retired_on)
        retiring.retire_unit(@payments, effective_on: @retired_on)
      end
      mark_left(@ada, on: @retired_on + 1)

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal(cause_id)
        assert_equal [ @ada.id ], change_back.left_out(cause_id)
        change_back.change_back_group(cause_id)
      end
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert [ @payments, @checkout ].none? { structure.unit(it).retired }
      assert_equal [ @group ], structure.declared_structures.fetch(@payments).kinds.map(&:id)
      assert_equal [ @grace.id ], as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id) }
      assert_empty as_tenant { OrgMembership.where(person_id: @ada.id) }
    end

    # The change back passes over a returning unit's placement only when it ended with that unit's retirement; this rule keeps that sound.
    should "refuse in one request a parent's retirement dated before a sub-unit's later move out or retirement" do
      platform = create_unit("Platform", @tribe)
      basket = create_unit("Basket", @squad, parent_id: @payments)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: SecureRandom.uuid_v7)
        planned.move_unit(@checkout, platform, effective_on: @retired_on + 1)
        planned.retire_unit(basket, effective_on: @retired_on + 2)

        error = assert_raises(RuntimeError) { planned.retire_unit(@payments, effective_on: @retired_on) }
        assert_equal "A unit can't retire before its last change on #{@retired_on + 2}", error.message
        error = assert_raises(RuntimeError) { planned.retire_unit(@payments, effective_on: @retired_on + 1) }
        assert_equal "A unit can't retire before its last change on #{@retired_on + 2}", error.message
      end
      assert_not as_tenant { OrgGraph::Repository.new.load_structure }.unit(@payments).retired
    end

    should "bring back the structure of each unit retired in one change" do
      basket = create_unit("Basket", @squad, parent_id: @payments)
      basket_group = SecureRandom.uuid_v7
      declare_group(@checkout)
      declare_group(basket, level_id: basket_group)
      cause_id = SecureRandom.uuid_v7
      as_tenant do
        retiring = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:)
        [ @checkout, basket ].each { retiring.retire_unit(it, effective_on: @retired_on) }
      end

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }

      structures = as_tenant { OrgGraph::Repository.new.load_structure }.declared_structures
      assert_equal [ [ @group ], [ basket_group ] ], [ @checkout, basket ].map { structures.fetch(it).kinds.map(&:id) }
    end

    should "send each part of a retirement to the whole change" do
      cause_id = retirement_cause(@checkout)

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        OrgUnitActivity.caused_by(cause_id).each do |entry|
          assert_equal OrgGraph::ChangeBackHandler::WHOLE_RETIREMENT, change_back.refusal(entry)
        end
        assert_nil change_back.group_refusal(cause_id)
      end
    end

    should "refuse a retirement through a succession, naming the unit" do
      basket = create_unit("Basket", @squad, parent_id: @payments)
      as_tenant do
        @system.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @checkout ], successor_ids: [ basket ],
                                                        effective_on: @retired_on, retire_predecessors: true)
      end

      assert_change_back_refused(latest_cause(@checkout), "Checkout was retired through a succession, so it can't come back")
    end

    should "refuse while the parent is retired too" do
      child_cause = retirement_cause(@checkout)
      as_tenant { @system.retire_unit(@payments, effective_on: @retired_on) }

      assert_change_back_refused(child_cause, "Payments is retired too, so change its retirement back first")
    end

    should "refuse while the parent is retired through a succession, saying it can't come back" do
      child_cause = retirement_cause(@checkout)
      treasury = create_unit("Treasury", @tribe)
      as_tenant do
        @system.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ treasury ],
                                                        effective_on: @retired_on, retire_predecessors: true)
      end

      assert_change_back_refused(child_cause, "Payments was retired through a succession, so it can't come back")
    end

    should "refuse while the parent is retired by an HRIS, saying it can't come back" do
      as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @start, field: "department") }
      engineering, team = Array.new(2) { SecureRandom.uuid_v7 }
      as_tenant do
        @system.add_level(team, "Team", parent_ids: [ @department ], top: false, effective_on: @start)
        @system.create_unit(engineering, "Engineering", level_id: @department, effective_on: @start, provider: "hibob",
                                                         external_ref: "department/dept-7")
      end
      platform = create_unit("Platform", team, parent_id: engineering)
      child_cause = retirement_cause(platform)
      as_tenant { @system.retire_unit(engineering, effective_on: @retired_on, provider: "hibob") }

      assert_change_back_refused(child_cause, "#{HrisConfig.provider_label('hibob')} retired Engineering, so it can't come back")
    end

    should "refuse a member an HRIS supplies, naming them while they are still employed (#784)" do
      as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @start, field: "department") }
      engineering = SecureRandom.uuid_v7
      as_tenant do
        @system.create_unit(engineering, "Engineering", level_id: @department, effective_on: @start, provider: "hibob",
                                                         external_ref: "department/dept-7")
        @people.set_membership(@ada.id, engineering, provider: "hibob", effective_on: @start.iso8601)
        @system.retire_unit(engineering, effective_on: @retired_on, provider: "hibob")
      end

      assert_change_back_refused(latest_cause(engineering),
                                 "#{HrisConfig.provider_label('hibob')} supplies #{@ada.name}'s membership; change it there")
    end

    should "name the HRIS that supplies a retired unit by its label" do
      as_tenant { @admin.set_level_provider(@department, "hibob", effective_on: @start, field: "department") }
      engineering = SecureRandom.uuid_v7
      as_tenant do
        @system.create_unit(engineering, "Engineering", level_id: @department, effective_on: @start, provider: "hibob",
                                                         external_ref: "department/dept-7")
        @system.retire_unit(engineering, effective_on: @retired_on, provider: "hibob")
      end

      assert_equal "#{HrisConfig.provider_label('hibob')} supplies this; change it there",
                   as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal(latest_cause(engineering)) }
    end

    should "change back alone a rename made in the same request as a retirement, and the retirement after it" do
      platform = rename_with_retirement
      rename = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitRenamed") }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.refusal(rename)
        change_back.change_back(rename)
      end
      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert as_tenant { OrgUnit.find(@checkout).retired_on }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal("plan-apply")
        change_back.change_back_group("plan-apply")
      end
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "change back a chain of renames made with a retirement, the later one changed back alone first" do
      platform = rename_chain_with_retirement
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(later_rename) }
      assert_equal "Core", as_tenant { OrgUnit.find(platform).name }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal("plan-apply")
        change_back.change_back_group("plan-apply")
      end
      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "still refuse a chain of renames made with a retirement once another rename follows the one changed back alone" do
      platform = rename_chain_with_retirement
      as_tenant do
        OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(later_rename)
        @admin.rename_unit(platform, "Hub", effective_on: @retired_on + 1)
      end

      assert_change_back_refused("plan-apply", "Renaming Hub on #{@retired_on + 1} replaced this since, so it can't be changed back")
      assert_equal "Hub", as_tenant { OrgUnit.find(platform).name }
      assert as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "change back a chain of renames made with a retirement once the later one was changed back and redone" do
      platform = rename_chain_with_retirement
      as_tenant do
        rename = later_rename
        OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(rename)
        OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(OrgUnitActivity.find_by!(changes_back_id: rename.event_id))
      end
      assert_equal "Base", as_tenant { OrgUnit.find(platform).name }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal("plan-apply")
        change_back.change_back_group("plan-apply")
      end
      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "change back a rename made with a retirement whose own change back was changed back since" do
      platform = rename_with_retirement
      rename = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitRenamed") }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(rename) }
      inverse = as_tenant { OrgUnitActivity.find_by!(changes_back_id: rename.event_id) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(inverse) }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal("plan-apply")
        change_back.change_back_group("plan-apply")
      end
      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "pass over the later rename of a chain made with a retirement once it went back and forth three times" do
      platform = rename_chain_with_retirement
      3.times.inject(as_tenant { later_rename }) do |step, _|
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(step) }
        as_tenant { OrgUnitActivity.find_by!(changes_back_id: step.event_id) }
      end
      assert_equal "Core", as_tenant { OrgUnit.find(platform).name }

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "name a rename made with a retirement that was changed back, then restored from a day before it" do
      platform = rename_with_retirement
      rename = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitRenamed") }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(rename) }
      inverse = as_tenant { OrgUnitActivity.find_by!(changes_back_id: rename.event_id) }
      as_tenant do
        OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(inverse, effective_on: (@retired_on - 1).iso8601)
      end

      reason = "A change to Core was changed back, then restored from a day before it; change that back first"
      assert_equal reason, as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
      assert_equal "Core", as_tenant { OrgUnit.find(platform).name }
    end

    should "name a move made with a retirement that was changed back, then restored from a day before it" do
      platform = create_unit("Platform", @tribe)
      basket = create_unit("Basket", @squad, parent_id: @payments)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.move_unit(basket, platform, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end
      move = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitMoved", unit_id: basket) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(move) }
      inverse = as_tenant { OrgUnitActivity.find_by!(changes_back_id: move.event_id) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(inverse, effective_on: (@retired_on - 1).iso8601) }

      refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
      assert_match "was changed back, then restored from a day before it; change that back first", refusal
    end

    should "pass over a rename made with a retirement that was changed back, redone and changed back again" do
      platform = rename_with_retirement
      rename = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitRenamed") }
      3.times.inject(rename) do |step, _|
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back(step) }
        as_tenant { OrgUnitActivity.find_by!(changes_back_id: step.event_id) }
      end
      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "change back alone a rename made in the same request as a retirement that withdrew a structure" do
      declare_group(@checkout)
      platform = rename_with_retirement
      rename = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitRenamed") }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.refusal(rename)
        change_back.change_back(rename)
      end

      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "refuse alone a rename made in a request that declared or withdrew another unit's structure, retiring or not" do
      { "plan-withdraw" => lambda { |planned, unit|
          declare_group(unit)
          planned.withdraw_structure(unit, conversion: {}, effective_on: @retired_on)
        },
        "plan-declare" => lambda { |planned, unit|
          planned.declare_structure(unit, levels: [ { level_id: SecureRandom.uuid_v7, name: "Crew", parent_level_ids: [], top: true } ],
                                          conversion: {}, effective_on: @retired_on)
        } }.each do |kind, structure_change|
        %w[alone retiring].each do |with|
          cause_id = "#{kind}-#{with}"
          platform, leaf, lab = create_unit("Platform", @tribe), create_unit("Leaf", @squad, parent_id: @payments), create_unit("Lab", @tribe)
          rename = as_tenant do
            planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id:)
            planned.rename_unit(platform, "Core", effective_on: @retired_on)
            planned.retire_unit(leaf, effective_on: @retired_on) if with == "retiring"
            structure_change.call(planned, lab)
            OrgUnitActivity.find_by!(cause_id:, event_type: "UnitRenamed")
          end

          assert_match(/\AThis came with a change to a unit's own structure/,
                       as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).refusal(rename) }, cause_id)
        end
      end
    end

    should "change back a retirement with the structure its request declared on another unit, and the types it gave" do
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      crew = SecureRandom.uuid_v7
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end

      change_back_whole("plan-apply")

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_not structure.declared_structures.key?(lab)
      assert_equal @squad, structure.unit(bench).level_id
    end

    should "change back a retirement with the structure its request withdrew from another unit, and the types it gave" do
      lab = create_unit("Lab", @tribe)
      declare_group(lab)
      bench = create_unit("Bench", @group, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.withdraw_structure(lab, conversion: { @group => @squad }, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end

      change_back_whole("plan-apply")

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_equal [ @group ], structure.declared_structures.fetch(lab).kinds.map(&:id)
      assert_equal @group, structure.unit(bench).level_id
    end

    should "refuse a retirement's request that changed another unit's structure's types" do
      lab = create_unit("Lab", @tribe)
      declare_group(lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.add_level(SecureRandom.uuid_v7, "Crew", structure_unit_id: lab, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end

      assert_equal "A change to Lab's structure came in the same change and can't be changed back, so neither can the retirement",
                   as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
    end

    should "refuse a structure changed back alone once a unit it retyped has moved out from beneath it" do
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      crew = SecureRandom.uuid_v7
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "declare")
                                         .declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                                                 conversion: { @squad => crew }, effective_on: @retired_on)
        @admin.move_unit(bench, @payments, effective_on: @retired_on + 1, conversion: { crew => @squad })
      end
      written = structure_events.to_a.size

      refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("declare") }
      assert_equal "Bench no longer sits beneath Lab", refusal
      assert_raises(RuntimeError, match: refusal) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("declare") }
      end

      assert_equal written, structure_events.to_a.size
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert structure.declared_structures.key?(lab)
      assert_equal [ @payments, @squad ], [ structure.unit(bench).parent_id, structure.unit(bench).level_id ]
    end

    should "refuse a structure changed back alone when its request also changed the type of a unit outside it" do
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      crew, guild = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      as_tenant do
        @system.add_level(guild, "Guild", parent_ids: [ @tribe ], top: false, effective_on: @start)
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-declare")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.change_unit_kind(@checkout, guild, effective_on: @retired_on)
      end
      written = structure_events.to_a.size

      refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-declare") }
      assert_equal "This came with a type change the structure's own change didn't make, which can't be changed back yet", refusal
      assert_raises(RuntimeError, match: refusal) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-declare") }
      end

      assert_equal written, structure_events.to_a.size
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_equal [ crew, guild ], [ structure.unit(bench).level_id, structure.unit(@checkout).level_id ]
    end

    should "change back a retirement whose request then declared a structure on the retired unit's parent" do
      crew = SecureRandom.uuid_v7
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(@checkout, effective_on: @retired_on)
        planned.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @retired_on + 1)
      end

      change_back_whole("plan-apply")

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_not structure.declared_structures.key?(@payments)
      assert_equal [ @payments, @squad ], [ structure.unit(@checkout).parent_id, structure.unit(@checkout).level_id ]
      assert_dated_as_now @checkout, from: @retired_on
      (@retired_on..@today).each { assert_not dated_on(it).structures.key?(@payments), "on #{it}" }
    end

    should "change back a retirement whose request withdrew its structure and moved a unit out first" do
      lab = create_unit("Lab", @tribe)
      declare_group(lab)
      bench = create_unit("Bench", @group, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.withdraw_structure(lab, conversion: { @group => @squad }, effective_on: @retired_on)
        planned.move_unit(bench, @payments, effective_on: @retired_on)
        planned.retire_unit(lab, effective_on: @retired_on)
      end

      change_back_whole("plan-apply")

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(lab).retired
      assert structure.declared_structures.key?(lab)
      assert_equal [ lab, @group ], [ structure.unit(bench).parent_id, structure.unit(bench).level_id ]
      [ lab, bench ].each { assert_dated_as_now it, from: @retired_on }
      (@retired_on..@today).each { assert dated_on(it).structures.key?(lab), "on #{it}" }
    end

    should "change back a membership ended and set again in the same request, in the order it would alone" do
      platform = create_unit("Platform", @tribe)
      as_tenant do
        @people.set_membership(@ada.id, platform, provider: "espalia", effective_on: @start.iso8601, allocation: 0.5)
        planned = OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.end_membership(@ada.id, platform, provider: "espalia", effective_on: @retired_on.iso8601)
        planned.set_membership(@ada.id, platform, provider: "espalia", effective_on: @retired_on.iso8601, allocation: 0.5)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                         .retire_unit(@checkout, effective_on: @retired_on)
      end

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal("plan-apply")
        change_back.change_back_group("plan-apply")
      end

      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
      assert_equal [ 0.5 ], as_tenant { OrgMembership.where(unit_id: platform, person_id: @ada.id).pluck(:allocation).map(&:to_f) }
    end

    should "change back a member of the retired unit ended and set again earlier in the same request" do
      as_tenant do
        planned = OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.end_membership(@ada.id, @checkout, provider: "espalia", effective_on: @retired_on.iso8601)
        planned.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: @retired_on.iso8601, allocation: 0.8)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                         .retire_unit(@checkout, effective_on: @retired_on)
      end

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal("plan-apply")
        change_back.change_back_group("plan-apply")
      end

      assert_equal [ 0.5, 0.5 ], as_tenant { OrgMembership.where(unit_id: @checkout).order(:person_id).pluck(:allocation).map(&:to_f) }
    end

    should "send a change to the retired unit itself to its whole request, and bring it back with the retirement" do
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.rename_unit(@checkout, "Checkout Old", effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end
      rename = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitRenamed") }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_equal OrgGraph::ChangeBackHandler::WHOLE_RETIREMENT, change_back.refusal(rename)
        change_back.change_back_group("plan-apply")
      end

      assert_equal "Checkout", as_tenant { OrgUnit.find(@checkout).name }
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "send the move of a unit out of the retired unit to its whole request, and bring both back" do
      core = create_unit("Core", @tribe)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.move_unit(@checkout, core, effective_on: @retired_on)
        planned.retire_unit(@payments, effective_on: @retired_on)
      end
      move = as_tenant { OrgUnitActivity.find_by!(cause_id: "plan-apply", event_type: "UnitMoved") }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_equal OrgGraph::ChangeBackHandler::WHOLE_RETIREMENT, change_back.refusal(move)
        change_back.change_back_group("plan-apply")
      end

      assert_nil as_tenant { OrgUnit.find(@payments).retired_on }
      assert_equal @payments, as_tenant { OrgUnit.find(@checkout).parent_id }
    end

    should "refuse on the page, as the write does, a request whose unit it moved may no longer sit beneath its old parent" do
      hub_level = SecureRandom.uuid_v7
      as_tenant do
        @system.add_level(hub_level, "Hub", effective_on: @start)
        @system.set_kind_parents(@squad, parent_ids: [ @tribe, hub_level ], top: false, effective_on: @start)
      end
      hub = create_unit("Hub", hub_level)
      platform = create_unit("Platform", @tribe)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.move_unit(@checkout, hub, effective_on: @retired_on)
        planned.retire_unit(platform, effective_on: @retired_on)
        @system.set_kind_parents(@squad, parent_ids: [ hub_level ], top: false, effective_on: @today)
      end

      assert_change_back_refused("plan-apply", "Squad can't sit under Tribe")
      assert_equal @retired_on, as_tenant { OrgUnit.find(platform).retired_on }
      assert_equal hub, as_tenant { OrgUnit.find(@checkout).parent_id }
    end

    should "give a retired unit's own reason when its parent changed type later in another request" do
      crew, cell, lead = Array.new(3) { SecureRandom.uuid_v7 }
      desk = create_unit("Desk", @pod, parent_id: @checkout)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true },
                                                       { level_id: cell, name: "Cell", parent_level_ids: [ crew ], top: false },
                                                       { level_id: lead, name: "Lead", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew, @pod => cell }, effective_on: @retired_on)
        planned.retire_unit(desk, effective_on: @retired_on)
        @admin.change_unit_kind(@checkout, lead, effective_on: @today)
      end

      assert_refused_whole "plan-apply", "Checkout's type changed since, so the retirement can't be changed back; change that back first"
    end

    should "refuse a retirement whose request then declared and withdrew a structure above it, naming the structure" do
      crew = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(bench, effective_on: @retired_on - 2)
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: {}, effective_on: @retired_on - 1)
        planned.withdraw_structure(lab, conversion: {}, effective_on: @retired_on)
      end

      assert_refused_whole "plan-apply",
                           "A change to Lab's structure came in the same change and can't be changed back, so neither can the retirement"
    end

    should "change back a structure declared once with its type changes alongside a retirement" do
      crew = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end

      assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_not structure.declared_structures.key?(lab)
      assert_equal @squad, structure.unit(bench).level_id
    end

    should "change back a structure declared twice in one request, each declaration with its own type changes" do
      crew = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      levels = [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ]
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels:, conversion: { @squad => crew }, effective_on: @retired_on)
        planned.withdraw_structure(lab, conversion: { crew => @squad }, effective_on: @retired_on)
        planned.declare_structure(lab, levels:, conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end

      assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_not structure.unit(@checkout).retired
      assert_not structure.declared_structures.key?(lab)
      assert_equal @squad, structure.unit(bench).level_id
    end

    should "leave a move's type changes to the move when it joins a structure declared earlier in the request" do
      crew = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      far = create_unit("Far", @tribe)
      desk = create_unit("Desk", @squad, parent_id: far)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.move_unit(desk, lab, effective_on: @retired_on, conversion: { @squad => crew })
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end
      written = structure_events.to_a.size

      credited = as_tenant do
        entries = OrgUnitActivity.caused_by("plan-apply").to_a
        declaration = entries.find { it.subject == "structure" }
        OrgGraph::ChangeBackHandler.new(actor: @admin_context).send(:structure_kinds, declaration, entries).map(&:unit_id)
      end
      assert_equal [ bench ], credited

      refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply") }
      assert_equal "Moving Desk into another structure came in the same change and can't be changed back, so neither can the retirement", refusal
      assert_raises(RuntimeError, match: refusal) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply") }
      end
      assert_equal written, structure_events.to_a.size
    end

    should "refuse a retirement's request whose structure retyped a unit that has since moved out from beneath it" do
      crew, team = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      as_tenant { @system.add_level(team, "Team", parent_ids: [ @tribe ], top: false, effective_on: @start) }
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
        @admin.move_unit(bench, @payments, effective_on: @retired_on + 1, conversion: { crew => team })
      end

      assert_refused_whole("plan-apply", "Bench no longer sits beneath Lab")
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert structure.unit(@checkout).retired
      assert_equal [ @payments, team ], [ structure.unit(bench).parent_id, structure.unit(bench).level_id ]
    end

    should "refuse a retirement's request whose structure retyped a unit whose type has changed since" do
      crew, mate = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true },
                                                 { level_id: mate, name: "Mate", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
        @admin.change_unit_kind(bench, mate, effective_on: @retired_on + 1)
      end

      assert_refused_whole("plan-apply", "Bench's type changed since, so Lab's structure can't be changed back; change that back first")
      assert_equal mate, as_tenant { OrgUnit.find(bench).level_id }
    end

    should "name a unit added to a structure the request declared, and say to move or retire it" do
      crew = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(bench, effective_on: @retired_on)
      end
      as_tenant { @system.create_unit(SecureRandom.uuid_v7, "Stool", level_id: crew, parent_id: lab, effective_on: @today) }

      assert_refused_whole("plan-apply", "Stool was added to Lab's units since, so Lab's structure can't be changed back; " \
                                         "move or retire Stool first")
    end

    should "pass over a later move that has been changed back when naming what stands in the way" do
      crew, mate = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      stool = create_unit("Stool", @squad, parent_id: @payments)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true },
                                                 { level_id: mate, name: "Mate", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
        @admin.change_unit_kind(bench, mate, effective_on: @retired_on + 1)
        @admin.move_unit(stool, lab, effective_on: @today, conversion: { @squad => crew })
      end
      change_back_whole(as_tenant { OrgUnitActivity.where(unit_id: stool, event_type: "UnitMoved").sole.cause_id })

      assert_refused_whole("plan-apply", "Bench's type changed since, so Lab's structure can't be changed back; change that back first")
    end

    should "give a retired unit's own reason when a nearer structure changed later in another request" do
      crew, other = Array.new(2) { SecureRandom.uuid_v7 }
      as_tenant { @system.set_kind_parents(@tribe, parent_ids: [ @department ], top: true, effective_on: @start) }
      hub = create_unit("Hub", @department)
      lab = create_unit("Lab", @tribe, parent_id: hub)
      declare_group(lab)
      bench = create_unit("Bench", @group, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(bench, effective_on: @retired_on - 1)
        planned.declare_structure(hub, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @tribe => crew }, effective_on: @retired_on)
        @admin.withdraw_structure(lab, conversion: {}, effective_on: @today)
        @admin.declare_structure(lab, levels: [ { level_id: other, name: "Other", parent_level_ids: [], top: true } ],
                                      conversion: {}, effective_on: @today)
      end

      assert_refused_whole "plan-apply", "Bench's unit type has been removed, so Bench can't come back"
    end

    should "give a retired unit's own reason when its type came from a structure withdrawn later in another request" do
      teal = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      declare_group(lab)
      sub = create_unit("Sub", @group, parent_id: lab)
      as_tenant do
        @admin.declare_structure(sub, levels: [ { level_id: teal, name: "Teal", parent_level_ids: [], top: true } ],
                                      conversion: {}, effective_on: @start)
      end
      reef = create_unit("Reef", teal, parent_id: sub)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.withdraw_structure(lab, conversion: { @group => @squad }, effective_on: @retired_on)
        planned.retire_unit(reef, effective_on: @retired_on)
        @admin.withdraw_structure(sub, conversion: {}, effective_on: @today)
      end

      assert_refused_whole "plan-apply", "Reef's unit type has been removed, so Reef can't come back"
    end

    should "refuse a retirement whose request withdrew the structure above it, then moved a unit out, naming the withdrawal" do
      lab = create_unit("Lab", @tribe)
      declare_group(lab)
      bench = create_unit("Bench", @group, parent_id: lab)
      bench2 = create_unit("Bench2", @group, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(bench2, effective_on: @retired_on)
        planned.withdraw_structure(lab, conversion: { @group => @squad }, effective_on: @retired_on + 1)
        planned.move_unit(bench, @payments, effective_on: @retired_on + 2)
      end

      assert_refused_whole "plan-apply",
                           "A change to Lab's structure came in the same change and can't be changed back, so neither can the retirement"
    end

    should "refuse a retirement whose request then declared a structure above it, once a unit it retyped moved out" do
      crew = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      till = create_unit("Till", @squad, parent_id: @payments)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(@checkout, effective_on: @retired_on - 1)
        planned.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @retired_on)
        @admin.move_unit(till, lab, effective_on: @retired_on + 1, conversion: { crew => @squad })
      end

      assert_refused_whole "plan-apply", "Till no longer sits beneath Payments"
    end

    should "refuse a retirement whose request then declared a structure above it, once another unit took its type" do
      crew = SecureRandom.uuid_v7
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(@checkout, effective_on: @retired_on - 1)
        planned.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: {}, effective_on: @retired_on)
        @admin.create_unit(SecureRandom.uuid_v7, "Kiosk", level_id: crew, parent_id: @payments, effective_on: @retired_on + 1)
      end

      assert_refused_whole "plan-apply", "Kiosk joined Payments's units since, so it has no type to go back to"
    end

    should "refuse a retirement whose request declared a structure above it, then retired a unit it retyped, naming the structure" do
      crew = SecureRandom.uuid_v7
      basket = create_unit("Basket", @squad, parent_id: @payments)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(@checkout, effective_on: @retired_on - 1)
        planned.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(basket, effective_on: @retired_on + 1)
      end

      assert_refused_whole "plan-apply",
                           "A change to Payments's structure came in the same change and can't be changed back, so neither can the retirement"
    end

    should "refuse a retirement whose request declared a structure above it, then retired the structure's unit, naming the structure" do
      crew = SecureRandom.uuid_v7
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(@checkout, effective_on: @retired_on - 1)
        planned.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(@payments, effective_on: @retired_on + 1)
      end

      assert_refused_whole "plan-apply",
                           "A change to Payments's structure came in the same change and can't be changed back, so neither can the retirement"
    end

    should "undo the latest of two structures above retired units first, the inner one declared after the outer" do
      ward, crew = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      till = create_unit("Till", @squad, parent_id: @payments)
      pod = create_unit("Pod", @pod, parent_id: @checkout)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(pod, effective_on: @retired_on - 1)
        planned.retire_unit(till, effective_on: @retired_on - 1)
        planned.declare_structure(@payments, levels: [ { level_id: ward, name: "Ward", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => ward }, effective_on: @retired_on)
        planned.declare_structure(@checkout, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: {}, effective_on: @retired_on + 1)
      end
      written = structure_events.to_a.size

      change_back_whole("plan-apply")

      undone = structure_events.to_a.drop(written).select { it.is_a?(OrgGraph::Events::TaxonomyDefined) }
      assert_equal [ @checkout, @payments ], undone.map { it.data[:structure_unit_id] }
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_empty structure.declared_structures.slice(@payments, @checkout)
      assert_equal [ false, false, @squad ], [ structure.unit(till).retired, structure.unit(pod).retired, structure.unit(@checkout).level_id ]
      [ till, pod, @checkout ].each { assert_dated_as_now it, from: @retired_on - 1 }
    end

    should "undo both structures above one retired unit, the outer one exposed once the inner one goes back" do
      ward, crew = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      pod = create_unit("Pod", @pod, parent_id: @checkout)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(pod, effective_on: @retired_on - 1)
        planned.declare_structure(@payments, levels: [ { level_id: ward, name: "Ward", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => ward }, effective_on: @retired_on)
        planned.declare_structure(@checkout, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: {}, effective_on: @retired_on + 1)
      end
      written = structure_events.to_a.size

      change_back_whole("plan-apply")

      undone = structure_events.to_a.drop(written).select { it.is_a?(OrgGraph::Events::TaxonomyDefined) }
      assert_equal [ @checkout, @payments ], undone.map { it.data[:structure_unit_id] }
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_empty structure.declared_structures.slice(@payments, @checkout)
      assert_equal [ false, @squad ], [ structure.unit(pod).retired, structure.unit(@checkout).level_id ]
      [ pod, @checkout ].each { assert_dated_as_now it, from: @retired_on - 1 }
    end

    should "refuse, in the preview as in the write, a retirement whose structure above it a later change replaced" do
      crew = SecureRandom.uuid_v7
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(@checkout, effective_on: @retired_on - 1)
        planned.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @retired_on)
        @admin.withdraw_structure(@payments, conversion: { crew => @squad }, effective_on: @retired_on + 1)
      end

      assert_refused_whole "plan-apply", "Payments's structure was withdrawn since, so the retirement can't be changed back; change that back first"
      assert as_tenant { OrgGraph::Repository.new.load_structure }.unit(@checkout).retired
    end

    should "name the later change, not a date, when the parent's structure stood withdrawn after the retirement (#784)" do
      crew = SecureRandom.uuid_v7
      as_tenant do
        @admin.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @start)
      end
      retirement = retirement_cause(@checkout)
      as_tenant do
        @admin.withdraw_structure(@payments, conversion: { crew => @squad }, effective_on: @retired_on + 1)
        @admin.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @today)
      end

      assert_refused_whole retirement, "Payments's structure changed since, so the retirement can't be changed back; change that back first"
      assert as_tenant { OrgGraph::Repository.new.load_structure }.unit(@checkout).retired
    end

    should "name the later change when the structure that stood withdrawn belongs to a unit named in lower case (#784)" do
      crew = SecureRandom.uuid_v7
      as_tenant do
        @admin.rename_unit(@payments, "payments", effective_on: @start)
        @admin.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @start)
      end
      retirement = retirement_cause(@checkout)
      as_tenant do
        @admin.withdraw_structure(@payments, conversion: { crew => @squad }, effective_on: @retired_on + 1)
        @admin.declare_structure(@payments, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                             conversion: { @squad => crew }, effective_on: @today)
      end

      assert_refused_whole retirement, "payments's structure changed since, so the retirement can't be changed back; change that back first"
    end

    should "name the later change when the structure that stood withdrawn is two units above the retired one (#784)" do
      crew, cell = Array.new(2) { SecureRandom.uuid_v7 }
      levels = [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true }, { level_id: cell, name: "Cell", parent_level_ids: [ crew ], top: false } ]
      as_tenant { @admin.declare_structure(@payments, levels:, conversion: { @squad => crew }, effective_on: @start) }
      till = create_unit("Till", cell, parent_id: @checkout)
      retirement = retirement_cause(till)
      as_tenant do
        @admin.withdraw_structure(@payments, conversion: { crew => @squad, cell => @pod }, effective_on: @retired_on + 1)
        @admin.declare_structure(@payments, levels:, conversion: { @squad => crew, @pod => cell }, effective_on: @today)
      end

      assert_refused_whole retirement, "Payments's structure changed since, so the retirement can't be changed back; change that back first"
    end

    should "change back a retirement whose request then withdrew the structure above it" do
      lab = create_unit("Lab", @tribe)
      declare_group(lab)
      bench = create_unit("Bench", @group, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(bench, effective_on: @retired_on)
        planned.withdraw_structure(lab, conversion: { @group => @squad }, effective_on: @retired_on + 1)
      end

      change_back_whole("plan-apply")

      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert structure.declared_structures.key?(lab)
      assert_equal [ lab, @group, false ], [ structure.unit(bench).parent_id, structure.unit(bench).level_id, structure.unit(bench).retired ]
      assert_dated_as_now bench, from: @retired_on
      (@retired_on..@today).each { assert dated_on(it).structures.key?(lab), "on #{it}" }
    end

    should "give a moved unit's own reason when a structure changed elsewhere in the same request" do
      hub_level, crew = Array.new(2) { SecureRandom.uuid_v7 }
      as_tenant do
        @system.add_level(hub_level, "Hub", effective_on: @start)
        @system.set_kind_parents(@squad, parent_ids: [ @tribe, hub_level ], top: false, effective_on: @start)
      end
      hub = create_unit("Hub", hub_level)
      platform = create_unit("Platform", @tribe)
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.move_unit(@checkout, hub, effective_on: @retired_on)
        planned.retire_unit(platform, effective_on: @retired_on)
        @system.set_kind_parents(@squad, parent_ids: [ hub_level ], top: false, effective_on: @today)
      end

      assert_refused_whole "plan-apply", "Squad can't sit under Tribe"
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert structure.unit(platform).retired
      assert_equal [ hub, crew ], [ structure.unit(@checkout).parent_id, structure.unit(bench).level_id ]
    end

    should "give the request's own reason, not blame a structure declared since beneath the one it changed (#784)" do
      hub_level, crew, pod = Array.new(3) { SecureRandom.uuid_v7 }
      as_tenant do
        @system.add_level(hub_level, "Hub", effective_on: @start)
        @system.set_kind_parents(@squad, parent_ids: [ @tribe, hub_level ], top: false, effective_on: @start)
      end
      hub = create_unit("Hub", hub_level)
      platform = create_unit("Platform", @tribe)
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.move_unit(@checkout, hub, effective_on: @retired_on)
        planned.retire_unit(platform, effective_on: @retired_on)
        @system.set_kind_parents(@squad, parent_ids: [ hub_level ], top: false, effective_on: @today)
        @admin.declare_structure(bench, levels: [ { level_id: pod, name: "Pod", parent_level_ids: [], top: true } ],
                                        conversion: {}, effective_on: @today)
      end

      assert_refused_whole "plan-apply", "Squad can't sit under Tribe"
    end

    should "give a moved unit's own reason when the structure it moved into changed in the same request" do
      hub_level, crew = Array.new(2) { SecureRandom.uuid_v7 }
      as_tenant do
        @system.add_level(hub_level, "Hub", effective_on: @start)
        @system.set_kind_parents(@squad, parent_ids: [ @tribe, hub_level ], top: false, effective_on: @start)
      end
      lab = create_unit("Lab", hub_level)
      platform = create_unit("Platform", @tribe)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.move_unit(@checkout, lab, effective_on: @retired_on)
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(platform, effective_on: @retired_on)
        @system.set_kind_parents(@squad, parent_ids: [ hub_level ], top: false, effective_on: @today)
      end

      assert_refused_whole "plan-apply", "Squad can't sit under Tribe"
    end

    should "give a retyped unit's own reason when the structure above it changed later in the same request" do
      hub_level, hub_squad, crew = Array.new(3) { SecureRandom.uuid_v7 }
      as_tenant do
        @system.add_level(hub_level, "Hub", effective_on: @start)
        @system.add_level(hub_squad, "Hub squad", parent_ids: [ hub_level ], top: false, effective_on: @start)
        @system.set_kind_parents(@squad, parent_ids: [ @tribe, hub_level ], top: false, effective_on: @start)
      end
      lab = create_unit("Lab", hub_level)
      bench = create_unit("Bench", @squad, parent_id: lab)
      platform = create_unit("Platform", @tribe)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.change_unit_kind(bench, hub_squad, effective_on: @retired_on)
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { hub_squad => crew }, effective_on: @retired_on)
        planned.retire_unit(platform, effective_on: @retired_on)
        @system.set_kind_parents(@squad, parent_ids: [ @tribe ], top: false, effective_on: @today)
      end

      assert_refused_whole "plan-apply", "Bench can't change to Squad, as these wouldn't fit: Bench under Lab (Hub)"
    end

    should "bring back a request that moved a unit and then retyped it, taking the type back before the move" do
      hub_level, hub_squad = Array.new(2) { SecureRandom.uuid_v7 }
      as_tenant do
        @system.add_level(hub_level, "Hub", effective_on: @start)
        @system.add_level(hub_squad, "Hub squad", parent_ids: [ hub_level ], top: false, effective_on: @start)
        @system.set_kind_parents(@squad, parent_ids: [ @tribe, hub_level ], top: false, effective_on: @start)
      end
      hub = create_unit("Hub", hub_level)
      platform = create_unit("Platform", @tribe)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.move_unit(@checkout, hub, effective_on: @retired_on)
        planned.change_unit_kind(@checkout, hub_squad, effective_on: @retired_on)
        planned.retire_unit(platform, effective_on: @retired_on)
      end

      as_tenant do
        assert_nil OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal("plan-apply")
        OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group("plan-apply")
      end

      assert_equal [ @payments, @squad ], as_tenant { OrgUnit.find(@checkout).then { [ it.parent_id, it.level_id ] } }
      assert_nil as_tenant { OrgUnit.find(platform).retired_on }
    end

    should "refuse the whole request, naming the parent, when a unit it moved would go back beneath a parent retired apart since" do
      core = create_unit("Core", @tribe)
      platform = create_unit("Platform", @tribe)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.move_unit(@checkout, core, effective_on: @retired_on)
        planned.retire_unit(platform, effective_on: @retired_on)
        @admin.retire_unit(@payments, effective_on: @retired_on)
      end

      assert_change_back_refused("plan-apply", "Payments is retired, so change its retirement back first")
      assert_equal @retired_on, as_tenant { OrgUnit.find(platform).retired_on }
      assert_equal core, as_tenant { OrgUnit.find(@checkout).parent_id }
    end

    should "send a member's move out of the retired unit to its whole request, on both units, and bring both back" do
      platform = create_unit("Platform", @tribe)
      as_tenant do
        OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                .move_membership(@ada.id, @checkout, platform, effective_on: @retired_on.iso8601)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                         .retire_unit(@checkout, effective_on: @retired_on)
      end
      moves = as_tenant { OrgUnitActivity.where(cause_id: "plan-apply", event_type: "MembershipMoved").to_a }

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_equal [ @checkout, platform ].sort, moves.map(&:unit_id).sort
        moves.each { assert_equal OrgGraph::ChangeBackHandler::WHOLE_RETIREMENT, change_back.refusal(it), it.unit_id }
        change_back.change_back_group("plan-apply")
      end

      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
      assert_equal [ 0.5, 0.5 ], as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:allocation).map(&:to_f) }
      assert_empty as_tenant { OrgMembership.where(unit_id: platform, person_id: @ada.id) }
    end

    should "change back with the retirement a rename made in the same request" do
      platform = rename_with_retirement

      as_tenant do
        change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
        assert_nil change_back.group_refusal("plan-apply")
        change_back.change_back_group("plan-apply")
      end

      assert_equal "Platform", as_tenant { OrgUnit.find(platform).name }
      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "refuse the whole change, writing nothing, to someone who couldn't change back the rename alone" do
      parent_owner = as_tenant { create(:person, tenant: @tenant) }
      as_tenant { @system.add_unit_owner(@payments, parent_owner.id, effective_on: @start) }
      platform = rename_with_retirement
      actor = member_context(parent_owner)

      refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor:).group_refusal("plan-apply") }
      assert_match(/can change Core/, refusal)
      assert_raises(OrgGraph::Authorization::Refused) do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor:).change_back_group("plan-apply") }
      end

      assert_equal "Core", as_tenant { OrgUnit.find(platform).name }
      assert as_tenant { OrgUnit.find(@checkout).retired_on }
    end

    should "bring the unit back and retire the unit the same request created" do
      basket = SecureRandom.uuid_v7
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.create_unit(basket, "Basket", level_id: @squad, parent_id: @payments, effective_on: @retired_on)
        planned.retire_unit(@checkout, effective_on: @retired_on)
      end

      change_back_whole("plan-apply")

      assert_nil as_tenant { OrgUnit.find(@checkout).retired_on }
      assert_equal @retired_on, as_tenant { OrgUnit.find(basket).retired_on }
    end

    should "refuse the whole change, readably, when a change in the same request belongs to no unit" do
      as_tenant do
        Rails.configuration.event_store.with_metadata(correlation_id: "plan-apply") do
          account = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
          AccountGrants::CommandHandler.new.add(:org_graph_editor, account, effective_on: @retired_on)
        end
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                         .retire_unit(@checkout, effective_on: @retired_on)
      end
      assert as_tenant { OrgUnitActivity.caused_by("plan-apply").exists?(unit_id: nil) }

      assert_change_back_refused("plan-apply", "Adding an Org Graph editor came in the same change " \
                                               "and can't be changed back, so neither can the retirement")
    end

    should "refuse the whole change, without naming them, when someone was marked as left in the same request" do
      leaver = as_tenant { create(:person, tenant: @tenant) }
      @tenant.update_columns(org_graph_people_projected_at: Time.current)
      as_tenant do
        OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply").mark_left(leaver.id, effective_on: @retired_on)
        OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
                                         .retire_unit(@checkout, effective_on: @retired_on)
      end

      assert_change_back_refused("plan-apply", "Marking someone as left came in the same change " \
                                               "and can't be changed back, so neither can the retirement")
    end

    should "need the right to place the unit beneath its parent, and to its structure when one comes back" do
      parent_owner, unit_owner, member = as_tenant { create_list(:person, 3, tenant: @tenant) }
      as_tenant do
        @system.add_unit_owner(@payments, parent_owner.id, effective_on: @start)
        @system.add_unit_owner(@checkout, unit_owner.id, effective_on: @start)
        @admin.declare_structure(@checkout, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                             conversion: {}, effective_on: @start)
      end
      cause_id = retirement_cause(@checkout)

      [ unit_owner, member ].each do |person|
        actor = member_context(person)
        refusal = as_tenant { OrgGraph::ChangeBackHandler.new(actor:).group_refusal(cause_id) }
        assert_match(/can place a unit beneath Payments/, refusal)
        assert_raises(OrgGraph::Authorization::Refused, match: refusal) do
          as_tenant { OrgGraph::ChangeBackHandler.new(actor:).change_back_group(cause_id) }
        end
      end
      owner = member_context(parent_owner)
      assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: owner).group_refusal(cause_id) }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: owner).change_back_group(cause_id) }
      assert_not as_tenant { OrgGraph::Repository.new.load_structure }.unit(@checkout).retired
    end

    should "refuse a unit that isn't found, rather than ask for the right to the root" do
      retirement_id = retire(@checkout)
      entry = as_tenant { OrgUnitActivity.find_by!(event_id: retirement_id) }
      as_tenant { OrgUnit.where(id: @checkout).delete_all }

      as_tenant do
        assert_equal "Unit not found", OrgGraph::ChangeBackHandler.new(actor: @admin_context).refusal(entry)
        assert_raises(RuntimeError, match: "Unit not found") do
          @admin.change_retirement_back(@checkout, changed_back_id: retirement_id, effective_on: @retired_on)
        end
      end
    end

    should "refuse while the history or the structure is rebuilt" do
      cause_id = retirement_cause(@checkout)

      [ OrgGraph::Projections::History, OrgGraph::Projections::Structure ].each do |projection|
        while_rebuilding(@tenant, projection) do
          assert_raises(ProjectionVersion::Rebuilding) do
            as_tenant { OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM).change_back_group(cause_id) }
          end
        end
      end
      assert as_tenant { OrgGraph::Repository.new.load_structure }.unit(@checkout).retired
    end

    should "name a later move into a structure the request declared, over the structure's own change" do
      crew = SecureRandom.uuid_v7
      lab = create_unit("Lab", @tribe)
      bench = create_unit("Bench", @squad, parent_id: lab)
      stool = create_unit("Stool", @squad, parent_id: @payments)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.declare_structure(lab, levels: [ { level_id: crew, name: "Crew", parent_level_ids: [], top: true } ],
                                       conversion: { @squad => crew }, effective_on: @retired_on)
        planned.retire_unit(bench, effective_on: @retired_on)
        @admin.move_unit(stool, lab, effective_on: @today, conversion: { @squad => crew })
      end

      assert_refused_whole("plan-apply", "Stool joined Lab's units since, so Lab's structure can't be changed back; change that back first")
      assert as_tenant { OrgUnit.find(bench).retired? }
    end

    should "name a parent's type change from the same request that the retired unit can't return beneath" do
      hub = SecureRandom.uuid_v7
      as_tenant { @system.add_level(hub, "Hub", effective_on: @start) }
      ops = create_unit("Ops", @tribe)
      desk = create_unit("Desk", @squad, parent_id: ops)
      as_tenant do
        planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
        planned.retire_unit(desk, effective_on: @retired_on - 1)
        planned.change_unit_kind(ops, hub, effective_on: @retired_on)
      end

      assert_refused_whole("plan-apply", "A change to Ops's type came in the same change and can't be changed back, so neither can the retirement")
      assert_equal hub, as_tenant { OrgUnit.find(ops).level_id }
    end
  end

  private

  def in_plan
    as_tenant { yield OrgGraph::CommandHandler.new(actor: @admin_context, cause_id: "plan-apply") }
  end

  def assert_left_out_of_every_part(person = @ada)
    as_tenant { OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply").retire_unit(@checkout, effective_on: @retired_on) }
    mark_left(person, on: @retired_on + 1)
    page = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context).items.find { it.group.cause_id == "plan-apply" } }
    assert_nil page.refusal, "the page offers the change back"

    change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
    as_tenant { change_back.change_back_group("plan-apply") }
    assert_equal [ person.id ], change_back.left_out_ids
    assert_not as_tenant { OrgMembership.exists?(unit_id: @checkout, person_id: person.id) }, "they stay out of the unit"
    parts = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context).items.find { it.group.cause_id == "plan-apply" }.parts }
    theirs = parts.select { it.entry.person_id == person.id }
    assert theirs.all?(&:left_in_place), "every part of theirs reads as left in place"
  end


  def reversed_pair_then_leaving
    as_tenant do
      @ada.update_columns(external_id: "ada-7", hris_source: "hibob")
      @system.set_fact_provider("employment_status", "hibob", effective_on: @start)
      @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 3, employment_status: "left", left_on: @start + 5)
      @people.sync_person(@ada.id, provider: "hibob", effective_on: @start + 3, employment_status: "employed")
      @people.set_membership(@ada.id, @checkout, provider: "espalia", effective_on: (@start + 6).iso8601, allocation: 0.5)
    end
    retirement_cause(@checkout).tap do
      as_tenant { @people.sync_person(@ada.id, provider: "hibob", effective_on: @today - 1, employment_status: "left", left_on: @retired_on) }
      assert_equal [ [ @start, "employed" ], [ @start + 3, "employed" ], [ @retired_on + 1, "left" ] ],
                   as_tenant { OrgGraph::Repository.new.employment_timeline(@ada.id) }
    end
  end

  def retirement_cause(unit_id)
    as_tenant { @admin.retire_unit(unit_id, effective_on: @retired_on) }
    latest_cause(unit_id)
  end

  def rename_with_retirement
    platform = create_unit("Platform", @tribe)
    as_tenant do
      planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
      planned.rename_unit(platform, "Core", effective_on: @retired_on)
      planned.retire_unit(@checkout, effective_on: @retired_on)
    end
    platform
  end

  def rename_chain_with_retirement
    platform = create_unit("Platform", @tribe)
    as_tenant do
      planned = OrgGraph::StructureCommandHandler.new(actor: @admin_context, cause_id: "plan-apply")
      planned.rename_unit(platform, "Core", effective_on: @retired_on)
      planned.rename_unit(platform, "Base", effective_on: @retired_on)
      planned.retire_unit(@checkout, effective_on: @retired_on)
    end
    platform
  end

  def later_rename = OrgUnitActivity.where(cause_id: "plan-apply", event_type: "UnitRenamed").order(:position).last

  def chapter_retired_across_a_gap
    chapter_kind = SecureRandom.uuid_v7
    as_tenant { @system.add_level(chapter_kind, "Chapter", effective_on: @start) }
    chapter = create_unit("Chapter One", chapter_kind)
    cause_id = retirement_cause(chapter)
    as_tenant do
      @system.remove_level(chapter_kind, effective_on: @retired_on + 1)
      @system.add_level(chapter_kind, "Chapter", effective_on: @today)
    end
    [ chapter, cause_id ]
  end

  def latest_cause(unit_id) = as_tenant { OrgUnitActivity.find_by!(event_id: latest_retirement_id, unit_id:).cause_id }

  def checkout_feed = OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@checkout), actor: @admin_context)

  def counting_statuses(&counted)
    as_tenant { OrgGraph::Repository.new }.tap do |repository|
      read = repository.method(:employment_timeline)
      repository.define_singleton_method(:employment_timeline) do |person_id|
        counted.call(person_id)
        read.call(person_id)
      end
    end
  end

  def marking = OrgGraph::CommandHandler.new(actor: @admin_context)

  def on_hibob(person)
    person.update_columns(external_id: "#{person.id}-hris", hris_source: "hibob")
    @system.set_fact_provider("employment_status", "hibob", effective_on: @start)
  end

  # A start after the sync's date, as a sync wrote it before starts were held to that date.
  def start_ahead(person, on)
    OrgGraph::Repository.new.with_person(person.id) { it.change_start_date(on, provider: "hibob", today: on) }
  end

  def start_corrections(person)
    as_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id))
           .of_type(OrgGraph::Events::StartDateChanged).map { it.data[:started_on].to_date }
    end
  end

  def mark_left(person, on:)
    @tenant.update_columns(org_graph_people_projected_at: Time.current)
    as_tenant { marking.mark_left(person.id, effective_on: on) }
  end

  def supplied_since_refusal(unit_id) = as_tenant { OrgGraph::Repository.new.load_structure.supplied_since_retirement_refusal(unit_id) }

  def supplied_since(name) = "#{HrisConfig.provider_label('hibob')} has supplied Department since #{name}'s retirement, " \
                              "so #{name} can't come back"

  def assert_brought_back(cause_id, *others)
    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      assert_nil change_back.group_refusal(cause_id)
      change_back.change_back_group(cause_id)
    end
    assert_equal [ @ada.id, @grace.id, *others.map(&:id) ].sort, as_tenant { OrgMembership.where(unit_id: @checkout).pluck(:person_id).sort }
  end

  # The unit comes back without the people who weren't employed on every day since, and the page named them first.
  def assert_left_out(cause_id, *people)
    unit_id = as_tenant { OrgUnitActivity.find_by!(cause_id:, event_type: "UnitRetired").unit_id }
    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      assert_nil change_back.group_refusal(cause_id)
      assert_equal people.map(&:id).sort, change_back.left_out(cause_id).sort
      change_back.change_back_group(cause_id)
      assert_equal people.map(&:id).sort, change_back.left_out_ids.sort, "the write tells its caller who it left out"
    end
    assert_not as_tenant { OrgGraph::Repository.new.load_structure }.unit(unit_id).retired
    assert_empty as_tenant { OrgMembership.where(unit_id:, person_id: people.map(&:id)) }
    assert_equal people.map(&:id).sort, reinstatement.data[:left_out_ids].sort
  end

  def reinstatement = structure_events.of_type([ OrgGraph::Events::UnitReinstated ]).to_a.last

  def assert_change_back_refused(cause_id, message)
    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      assert_equal message, change_back.group_refusal(cause_id)
      assert_raises(RuntimeError, match: message) { change_back.change_back_group(cause_id) }
    end
  end

  # The preview and the write give the same reason, and the write leaves nothing behind.
  def assert_refused_whole(cause_id, reason)
    written = structure_events.to_a.size
    assert_equal reason, as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).group_refusal(cause_id) }
    assert_raises(RuntimeError, match: reason) do
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @admin_context).change_back_group(cause_id) }
    end
    assert_equal written, structure_events.to_a.size
    assert_not as_tenant { OrgUnitActivity.where(changes_back_id: OrgUnitActivity.where(cause_id:).select(:event_id)).exists? }
  end

  def held_kinds_in_history
    as_tenant do
      OrgFactPeriod.current.where(subject_type: "level", fact: "kind").order(:effective_from).group_by(&:subject_id)
                   .transform_values { |rows| rows.map { [ it.effective_from, it.value, it.event_id ] } }
    end
  end

  def declare_group(unit_id, level_id: @group, on: @start)
    as_tenant do
      @admin.declare_structure(unit_id, levels: [ { level_id:, name: "Group", parent_level_ids: [], top: true } ],
                                        conversion: {}, effective_on: on)
    end
  end

  # Writes retirements as they were before UnitRetired named its withdrawal.
  def unlinked(&)
    build = OrgGraph::Events::UnitRetired.method(:new)
    OrgGraph::Events::UnitRetired.stub(:new, ->(data:) { build.call(data: data.except(:withdrawal_id)) }, &)
  end

  def member_context(person)
    user = create(:user)
    as_tenant { AuthorizationContext.new(user:, tenant_user: create(:tenant_user, tenant: @tenant, user:, person:), person:) }
  end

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

  def change_back_whole(cause_id)
    as_tenant do
      change_back = OrgGraph::ChangeBackHandler.new(actor: @admin_context)
      assert_nil change_back.group_refusal(cause_id)
      change_back.change_back_group(cause_id)
    end
  end

  def dated_on(date) = as_tenant { OrgGraph::AsOf.new(context: @admin_context, date:).call }

  # Dated history holds the unit where the structure has it, live, on each day from the given one.
  def assert_dated_as_now(unit_id, from:)
    now = as_tenant { OrgGraph::Repository.new.load_structure }.unit(unit_id)
    (from..@today).each do |date|
      unit = dated_on(date).units.find { it.id == unit_id }
      assert_equal [ now.parent_id, now.level_id ], [ unit&.parent_id, unit&.level_id ], "on #{date}"
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
