# frozen_string_literal: true

require "test_helper"

class OrgGraphPolicy::UnitRightsTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @admin = as_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def rights_for(unit_id, viewer: @admin)
    as_tenant do
      context = AuthorizationContext.new(user: viewer.user, tenant_user: viewer, person: viewer.person)
      OrgGraphPolicy::UnitRights.new(OrgGraphPolicy.new(context, :org_graph), OrgUnit.find(unit_id), OrgGraph::UnitsOverview.new)
    end
  end

  def state_rules(level_id, parent_ids:, top:)
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .set_kind_parents(level_id, parent_ids:, top:, effective_on: Date.current)
    end
  end

  should "offer a manager the Add form and their reports' drawers, but no unit rights (#632)" do
    lead = as_tenant { create(:person, tenant: @tenant) }
    report, other = as_tenant { [ create(:person, tenant: @tenant, manager: lead), create(:person, tenant: @tenant) ] }
    viewer = as_tenant { create(:tenant_user, tenant: @tenant, person: lead) }
    rights = rights_for(@org[:payments], viewer:)

    assert rights.add_members?
    assert as_tenant { rights.person?(report) }
    assert_not as_tenant { rights.person?(other) }
    assert_not rights.people?, "allocations and titles stay with admins and editors"
    assert_not rights.owners?
    assert_not rights.rename?
    assert_not rights.reshape?
    assert_not rights.structure?
  end

  should "offer a skip-level manager the Add form and the drawers of people below them, but no unit rights" do
    lead = as_tenant { create(:person, tenant: @tenant) }
    middle = as_tenant { create(:person, tenant: @tenant, manager: lead, status: "inactive") }
    grandreport = as_tenant { create(:person, tenant: @tenant, manager: middle) }
    viewer = as_tenant { create(:tenant_user, tenant: @tenant, person: lead) }
    rights = rights_for(@org[:payments], viewer:)

    assert rights.add_members?
    assert as_tenant { rights.person?(grandreport) }
    assert_not as_tenant { rights.person?(middle) }
    assert_not rights.people?
    assert_not rights.owners?
    assert_not rights.rename?
    assert_not rights.reshape?
    assert_not rights.structure?
  end

  should "offer no one a move or removal of a forgotten person's membership (#717)" do
    editor, owner = as_tenant do
      [ create(:tenant_user, tenant: @tenant, org_graph_editor: true, person: create(:person, tenant: @tenant)),
        create(:tenant_user, tenant: @tenant, person: @org[:ezra]) ]
    end
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .add_unit_owner(@org[:platform], @org[:ezra].id, effective_on: Date.current)
      @org[:brook].update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end

    [ @admin, editor, owner ].each do |viewer|
      rights = rights_for(@org[:platform], viewer:)
      memberships = as_tenant { OrgMembership.where(unit_id: @org[:platform]).includes(:person).index_by(&:person_id) }
      forgotten, remembered = memberships.values_at(@org[:brook].id, @org[:ada].id)

      assert as_tenant { rights.member?(remembered) }, "a remembered member stays movable"
      assert_not as_tenant { rights.member?(forgotten) }
      assert_empty as_tenant { rights.destinations(forgotten) }
    end
  end

  should "offer a unit whose kind states no rules any unit above its level, and the top" do
    rights = rights_for(@org[:payments])

    assert_equal %w[Engineering Checkout Platform], rights.parent_choices.map(&:name)
    assert rights.root_choice?
  end

  should "offer only the kinds a unit's kind lists, and the top only when it may sit there" do
    state_rules(@org[:squad], parent_ids: [ @org[:team], @org[:squad] ], top: false)
    rights = rights_for(@org[:payments])

    assert_equal %w[Checkout Platform], rights.parent_choices.map(&:name)
    assert_not rights.root_choice?
    assert rights.move?
  end

  should "offer a unit of its own kind once the kind lists itself" do
    state_rules(@org[:team], parent_ids: [ @org[:department], @org[:team] ], top: false)

    assert_equal %w[Engineering Platform], rights_for(@org[:checkout]).parent_choices.map(&:name)
  end

  should "offer only the top to a unit whose kind may sit nowhere else" do
    guild, ledger = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.add_level(guild, "Guild", effective_on: Date.current)
      structure.create_unit(ledger, "Ledger", level_id: guild, effective_on: Date.current)
    end
    state_rules(guild, parent_ids: [], top: true)
    rights = rights_for(ledger)

    assert_empty rights.parent_choices
    assert rights.root_choice?
  end

  should "allow a move dated into a structure since withdrawn only with the right to change it and the one it leaves (#988)" do
    group = SecureRandom.uuid_v7
    as_tenant do
      handler = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person))
      handler.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                 conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
      handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 5)
    end
    checkout = as_tenant { OrgUnit.find(@org[:checkout]) }

    assert rights_for(@org[:platform]).conversion_parent?(checkout, @org[:checkout])
    payments = as_tenant { OrgUnit.find(@org[:payments]) }
    assert_not rights_for(@org[:checkout]).conversion_parent?(payments, @org[:checkout]), "a unit beneath the one it moves"
    [ [ ->(unit) { unit.nil? }, "the one it leaves" ], [ ->(unit) { unit.present? }, "the one it joins" ] ].each do |right, missing|
      rights = rights_for(@org[:platform])
      rights.instance_variable_get(:@policy).stub(:edit_structure_of?, right) do
        assert_not rights.conversion_parent?(checkout, @org[:checkout]), "Allowed a move without the right to change #{missing}"
      end
    end
  end

  def declare_dated(unit, name, from:, until_on:, inner: @org[:squad])
    level = SecureRandom.uuid_v7
    as_tenant do
      @handler.declare_structure(@org[unit], levels: [ { level_id: level, name:, parent_level_ids: [ level ], top: true } ],
                                             conversion: { inner => level }, effective_on: Date.current - from)
      @handler.withdraw_structure(@org[unit], conversion: { level => inner }, effective_on: Date.current - until_on) if until_on
    end
    level
  end

  def dated_history = as_tenant { OrgGraph::Repository.new.load_structure }

  def refusal_reading(...) = assert_raises(OrgGraph::StructureAggregate::UnreadableHistory) { as_tenant { dated_history.declared_rules_held_across(...) } }.message

  context "with a dated parent (#1174)" do
    setup do
      @handler = as_tenant { OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)) }
      @on = (Date.current - 8).iso8601
    end

    should "leave out a parent whose structure had other rules on the declared days" do
      declare_dated(:checkout, "Group", from: 10, until_on: 7)
      declare_dated(:checkout, "Band", from: 6, until_on: 5)

      assert_match(/had other rules from/, refusal_reading(@org[:platform], @org[:checkout], @on))
      assert_not_includes as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on).map(&:name) }, "Checkout"
    end

    should "leave out a parent whose rules above changed on the withdrawn days" do
      declare_dated(:checkout, "Group", from: 10, until_on: 5)
      as_tenant { @handler.add_level(SecureRandom.uuid_v7, "Cell", effective_on: Date.current - 3) }

      assert_match(/\AThe rules above Checkout's structure changed on/, refusal_reading(@org[:platform], @org[:checkout], @on))
      assert_not_includes as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on).map(&:name) }, "Checkout"
    end

    should "leave out a parent whose structure above stood withdrawn on its withdrawn days" do
      area, cell = Array.new(2) { SecureRandom.uuid_v7 }
      as_tenant do
        @handler.declare_structure(@org[:engineering], levels: [ { level_id: area, name: "Area", parent_level_ids: [ area ], top: true },
                                                                 { level_id: cell, name: "Cell", parent_level_ids: [ area ], top: false } ],
                                                       conversion: { @org[:team] => area, @org[:squad] => cell }, effective_on: Date.current - 12)
      end
      declare_dated(:checkout, "Group", from: 10, until_on: 7, inner: cell)
      as_tenant { @handler.withdraw_structure(@org[:engineering], conversion: { area => @org[:team], cell => @org[:squad] }, effective_on: Date.current - 6) }
      error = assert_raises(OrgGraph::StructureAggregate::UnreadableHistory) do
        as_tenant { dated_history.withdrawn_rules_held_across(@org[:platform], @org[:checkout], @on) }
      end
      assert_match(/\AEngineering's structure stood withdrawn on/, error.message)

      rights = rights_for(@org[:platform])
      # The declared side refuses this history first; let it pass so the withdrawn read is the one asked.
      rights.stub(:fits_held?, true) do
        assert_not_includes as_tenant { rights.dated_parent_choices(@on).map(&:name) }, "Checkout"
      end
    end

    should "leave out a parent no type of the moved unit may sit under on the withdrawn days, which the command refuses too" do
      as_tenant do
        @handler.move_unit(@org[:payments], nil, effective_on: Date.current - 21)
        @handler.set_kind_parents(@org[:squad], parent_ids: [], top: true, effective_on: Date.current - 20)
      end
      group = SecureRandom.uuid_v7
      as_tenant do
        @handler.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                    conversion: {}, effective_on: Date.current - 10)
        @handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:team] }, effective_on: Date.current - 5)
      end

      held = as_tenant { dated_history.declared_rules_held_across(@org[:platform], @org[:checkout], @on) }
      assert_includes held.fitting_kind_ids, group, "the declared days take a Group"
      assert_not_includes as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on).map(&:name) }, "Checkout"
      [ @org[:team], @org[:squad] ].each do |withdrawn|
        assert_raises(RuntimeError) do
          as_tenant do
            @handler.move_unit(@org[:platform], @org[:checkout], effective_on: @on, conversion: { @org[:team] => group },
                                                                 withdrawn_conversion: { @org[:team] => withdrawn })
          end
        end
      end
    end

    should "raise any other error, rather than leave the parent out" do
      declare_dated(:checkout, "Group", from: 10, until_on: 5)
      loaded = dated_history
      loaded.define_singleton_method(:declared_rules_held_across) { |*| raise "a bug" }
      repository = OrgGraph::Repository.new
      repository.define_singleton_method(:load_structure) { loaded }

      OrgGraph::Repository.stub(:new, repository) do
        assert_equal "a bug", assert_raises(RuntimeError) { as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on) } }.message
      end
    end
  end

  context "with a unit's own structure (#494)" do
    setup do
      group = SecureRandom.uuid_v7
      as_tenant do
        admin = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
        OrgGraph::StructureCommandHandler.new(actor: admin).declare_structure(
          @org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                           conversion: { @org[:squad] => group }, effective_on: Date.current
        )
      end
    end

    should "offer a unit in the top structure the units inside it, as a move that converts" do
      assert_equal %w[Checkout Payments], rights_for(@org[:platform]).conversion_parent_choices.map(&:name)
      assert rights_for(@org[:platform]).move?
    end

    should "offer a unit inside it a move out into the organisation's structure (#521)" do
      assert_equal %w[Engineering Platform], rights_for(@org[:payments]).conversion_parent_choices.map(&:name)
    end

    should "offer no move that stays in the structure in force" do
      assert_empty rights_for(@org[:checkout]).conversion_parent_choices
    end

    should "offer a unit that declares a structure a move into another, which it keeps (#521)" do
      tribe = SecureRandom.uuid_v7
      as_tenant do
        admin = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
        OrgGraph::StructureCommandHandler.new(actor: admin).declare_structure(
          @org[:platform], levels: [ { level_id: tribe, name: "Tribe", parent_level_ids: [ tribe ], top: true } ],
                           conversion: {}, effective_on: Date.current
        )
      end

      assert_equal %w[Platform], rights_for(@org[:checkout]).conversion_parent_choices.map(&:name)
      assert_equal %w[Engineering Platform], rights_for(@org[:payments]).conversion_parent_choices.map(&:name)
    end

    should "offer a unit inside it a move out to the top of the organisation's structure (#521)" do
      rights = rights_for(@org[:payments])

      assert rights.root_conversion_choice?
      assert_not rights.root_choice?
      assert_not rights_for(@org[:checkout]).root_conversion_choice?
    end

    should "offer no move out to the top when no type of the organisation's may sit there" do
      state_rules(@org[:team], parent_ids: [ @org[:department] ], top: false)
      state_rules(@org[:squad], parent_ids: [ @org[:team] ], top: false)

      assert_not rights_for(@org[:payments]).root_conversion_choice?
    end

    should "offer no move out to the top without the right to change either structure, or to add a unit at the top" do
      { "the one it leaves" => [ :edit_structure_of?, ->(unit) { unit.nil? } ],
        "the organisation's" => [ :edit_structure_of?, ->(unit) { unit.present? } ],
        "the top" => [ :create_unit?, ->(parent) { parent.present? } ] }.each do |missing, (predicate, right)|
        rights = rights_for(@org[:payments])
        rights.instance_variable_get(:@policy).stub(predicate, right) do
          assert_not rights.root_conversion_choice?, "Offered the top without the right over #{missing}"
        end
      end
    end

    should "offer a move across only with the right to change both structures" do
      [ [ ->(unit) { unit.nil? }, "the one it leaves" ], [ ->(unit) { unit.present? }, "the one it joins" ] ].each do |right, missing|
        rights = rights_for(@org[:payments])
        rights.instance_variable_get(:@policy).stub(:edit_structure_of?, right) do
          assert_empty rights.conversion_parent_choices, "Offered a move without the right to change #{missing}"
        end
      end
    end
  end

  context "for a past date, with Checkout's structure declared then and withdrawn since (#1165)" do
    setup do
      group = SecureRandom.uuid_v7
      as_tenant do
        actor = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
        handler = OrgGraph::StructureCommandHandler.new(actor:)
        handler.set_kind_parents(@org[:squad], parent_ids: [ @org[:team], @org[:squad] ], top: false, effective_on: Date.current - 12)
        handler.declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                                                   conversion: { @org[:squad] => group }, effective_on: Date.current - 10)
        handler.withdraw_structure(@org[:checkout], conversion: { group => @org[:squad] }, effective_on: Date.current - 5)
      end
      @on = (Date.current - 8).iso8601
    end

    should "offer Checkout and the units in its structure then" do
      rights = rights_for(@org[:platform])

      assert_equal %w[Checkout Payments], as_tenant { rights.dated_parent_choices(@on).map(&:name) }
      assert rights.move?(@on)
    end

    should "leave out a parent whose history the structure can't read, and still offer the rest" do
      payments = @org[:payments]
      OrgGraph::StructureAggregate.alias_method :real_structures_held_across, :structures_held_across
      OrgGraph::StructureAggregate.define_method(:structures_held_across) do |unit_id, parent_id, on|
        raise OrgGraph::StructureAggregate::UnreadableHistory, "unreadable" if parent_id == payments

        real_structures_held_across(unit_id, parent_id, on)
      end

      assert_equal %w[Checkout], as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on).map(&:name) }
    ensure
      OrgGraph::StructureAggregate.alias_method :structures_held_across, :real_structures_held_across
      OrgGraph::StructureAggregate.remove_method :real_structures_held_across
    end

    should "offer only a parent whose held structure the move step would describe" do
      payments = @org[:payments]
      OrgGraphPolicy::UnitRights.alias_method :real_held_structures, :held_structures
      OrgGraphPolicy::UnitRights.define_method(:held_structures) do |structure, parent, on|
        real_held_structures(structure, parent, on) unless parent.id == payments
      end

      assert_equal %w[Checkout], as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on).map(&:name) }
    ensure
      OrgGraphPolicy::UnitRights.alias_method :held_structures, :real_held_structures
      OrgGraphPolicy::UnitRights.remove_method :real_held_structures
    end

    should "offer nothing to someone who may change Checkout's structure but not the one above it" do
      checkout = @org[:checkout]
      engineering = @org[:engineering]
      OrgGraphPolicy::UnitRights.alias_method :real_held_structures, :held_structures
      OrgGraphPolicy::UnitRights.define_method(:held_structures) { |*| [ checkout, engineering ] }
      OrgGraphPolicy.alias_method :real_edit_structure_of?, :edit_structure_of?
      OrgGraphPolicy.define_method(:edit_structure_of?) { |unit| unit&.id != engineering && real_edit_structure_of?(unit) }

      assert_empty as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on) }
    ensure
      OrgGraphPolicy::UnitRights.alias_method :held_structures, :real_held_structures
      OrgGraphPolicy::UnitRights.remove_method :real_held_structures
      OrgGraphPolicy.alias_method :edit_structure_of?, :real_edit_structure_of?
      OrgGraphPolicy.remove_method :real_edit_structure_of?
    end

    should "leave out a parent whose withdrawn days the structure can't read" do
      payments = @org[:payments]
      OrgGraph::StructureAggregate.alias_method :real_withdrawn_rules_held_across, :withdrawn_rules_held_across
      OrgGraph::StructureAggregate.define_method(:withdrawn_rules_held_across) do |unit_id, parent_id, on|
        raise OrgGraph::StructureAggregate::UnreadableHistory, "no rules stood above then" if parent_id == payments

        real_withdrawn_rules_held_across(unit_id, parent_id, on)
      end

      assert_equal %w[Checkout], as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on).map(&:name) }
    ensure
      OrgGraph::StructureAggregate.alias_method :withdrawn_rules_held_across, :real_withdrawn_rules_held_across
      OrgGraph::StructureAggregate.remove_method :real_withdrawn_rules_held_across
    end

    should "offer nothing to someone who may put a unit there but not change Checkout's structure" do
      checkout = @org[:checkout]
      OrgGraphPolicy.alias_method :real_edit_structure_of?, :edit_structure_of?
      OrgGraphPolicy.define_method(:edit_structure_of?) { |unit| unit&.id != checkout && real_edit_structure_of?(unit) }

      assert_empty as_tenant { rights_for(@org[:platform]).dated_parent_choices(@on) }
    ensure
      OrgGraphPolicy.alias_method :edit_structure_of?, :real_edit_structure_of?
      OrgGraphPolicy.remove_method :real_edit_structure_of?
    end
  end
end
