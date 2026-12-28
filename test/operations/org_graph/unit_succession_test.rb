# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# Retire, merge and split from the unit drawer (#138): each one change under
# one cause, with the caller as actor.
class Operations::OrgGraph::UnitSuccessionTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include RebuildLock

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @owner = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant, name: "Gil Ostrom"))
      @stranger = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .add_unit_owner(@org[:checkout], @owner.person.id, effective_on: "2026-01-05")
    end
  end

  def call(operation, as: @admin, **params)
    ActsAsTenant.with_tenant(@tenant) do
      context = AuthorizationContext.new(user: as.user, tenant_user: as, person: as.person)
      operation.call(context: context, params: params)
    end
  end

  def unit(id) = ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(id) }

  def units_of(person) = ActsAsTenant.with_tenant(@tenant) { OrgMembership.where(person_id: @org[person].id).pluck(:unit_id) }

  def event_store = Rails.configuration.event_store

  # Every event sharing the cause of the last event of this type.
  def caused_with(type)
    cause = event_store.read.of_type(type).last.metadata[:correlation_id]
    event_store.read.to_a.select { |event| event.metadata[:correlation_id] == cause }.map { |event| event.class.name.demodulize }
  end

  GUARD = -> { RuntimeError.new("Platform is retired") }
  BUGS = [ -> { FrozenError.new("can't modify frozen Hash: {secret: 1}") }, -> { Class.new(ArgumentError).new("an id: hb-1") } ].freeze

  def with_handler_raising(error, from:, &)
    handler = Object.new
    %i[check_succession! check_new_unit! create_unit apply_succession].each do |step|
      handler.define_singleton_method(step) { |*, **| step == from ? raise(error) : nil }
    end
    handler.define_singleton_method(:at_one_moment) { |&block| block.call }
    OrgGraph::StructureCommandHandler.stub(:new, handler, &)
  end

  # The members are counted just before the aggregate is called, outside the
  # rescue that turns its refusals into messages.
  def assert_bug_before_the_aggregate_surfaces(operation, &write)
    bug = RuntimeError.new("undefined step")
    operation.define_method(:active_memberships) { |*| raise bug }
    assert_same bug, assert_raises(RuntimeError, &write)
  ensure
    operation.remove_method(:active_memberships)
  end

  def assert_guards_refuse_and_bugs_surface(from: :apply_succession, &write)
    with_handler_raising(GUARD.call, from:) do
      assert_equal "Platform is retired", assert_raises(Operations::Base::ParameterError, &write).message
    end
    BUGS.map(&:call).each do |bug|
      with_handler_raising(bug, from:) { assert_same bug, assert_raises(bug.class, &write) }
    end
  end

  # The rights refusal comes first, so it gives away nothing the caller
  # couldn't already read: not the HRIS, a sub-unit or a member.
  def assert_refused_before(*hidden, &write)
    error = assert_raises(OrgGraph::Authorization::Refused, &write)
    hidden.each { |detail| assert_no_match(/#{detail}/, error.message) }
  end

  # Faye has left, and her row in the unit stays until it retires.
  def with_leaver_in(key)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .set_membership(@org[:faye].id, @org[key], **OrgGraphFixture::PROVENANCE)
    end
  end

  context "RetireUnit" do
    should "end every membership in the unit under the retirement's cause, naming the caller" do
      with_leaver_in(:payments)
      result = call(Operations::OrgGraph::RetireUnit, unit_id: @org[:payments], effective_on: "2026-11-02")

      assert_equal({ unit_id: @org[:payments], memberships_ended: 1, effective_on: "2026-11-02" }, result)
      assert unit(@org[:payments]).retired?
      assert_empty units_of(:dot)
      assert_equal @admin.person.id, event_store.read.of_type(OrgGraph::Events::UnitRetired).last.data[:retired_by_id]
      assert_includes caused_with(OrgGraph::Events::UnitRetired), "MembershipEnded"
    end

    should "refuse while the member list is rebuilt, saying to try again" do
      error = while_rebuilding(@tenant, OrgGraph::Projections::Members) do
        assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::RetireUnit, unit_id: @org[:payments], effective_on: "2026-11-02")
        end
      end

      assert_equal "The Org Graph is being rebuilt; try again in a minute.", error.message
      assert_not unit(@org[:payments]).retired?
    end

    should "refuse a unit with live sub-units, naming them" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::RetireUnit, unit_id: @org[:checkout])
      end

      assert_equal "Move or retire Checkout's sub-units first: Payments", error.message
      assert_not unit(@org[:checkout]).retired?
    end

    should "refuse a unit the HRIS supplies, naming it" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::RetireUnit, unit_id: @org[:engineering])
      end

      assert_equal "HiBob supplies Engineering; change it there", error.message
    end

    should "refuse someone who can't change the unit, saying who may" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::RetireUnit, as: @owner, unit_id: @org[:platform])
      end

      assert_match(/owner of Platform/, error.message)
      assert_not unit(@org[:platform]).retired?
    end

    should "refuse someone who can't change the unit before saying who supplies it or what sits beneath it" do
      assert_refused_before("HiBob", "Platform", "Checkout") do
        call(Operations::OrgGraph::RetireUnit, as: @owner, unit_id: @org[:engineering])
      end
      assert_not unit(@org[:engineering]).retired?
    end
  end

  context "MergeUnit" do
    should "move everyone into the unit that carries on and retire the other, under one cause" do
      result = call(Operations::OrgGraph::MergeUnit, unit_id: @org[:payments], into_unit_id: @org[:platform],
                                                     effective_on: "2026-11-02")

      assert_equal 1, result[:memberships_moved]
      assert unit(@org[:payments]).retired?
      assert_equal [ @org[:platform] ], units_of(:dot)
      caused = caused_with(OrgGraph::Events::UnitSucceeded)
      assert_includes caused, "UnitRetired"
      assert_includes caused, "MembershipMoved"
    end

    should "refuse merging a unit into itself, or one with live sub-units" do
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::MergeUnit, unit_id: @org[:platform], into_unit_id: @org[:platform])
      end
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::MergeUnit, unit_id: @org[:checkout], into_unit_id: @org[:platform])
      end
      assert_match(/sub-units first: Payments/, error.message)
    end

    should "refuse merging into a unit the HRIS supplies" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::MergeUnit, unit_id: @org[:payments], into_unit_id: @org[:engineering])
      end
      assert_equal "HiBob supplies Engineering; change it there", error.message
      assert_not ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@org[:payments]).retired? }
    end

    should "refuse an owner merging into a unit they can't change" do
      assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::MergeUnit, as: @owner, unit_id: @org[:payments], into_unit_id: @org[:platform])
      end
      assert_not unit(@org[:payments]).retired?
    end

    should "refuse someone who can't change both units before saying who supplies one or what sits beneath it" do
      assert_refused_before("HiBob") do
        call(Operations::OrgGraph::MergeUnit, as: @owner, unit_id: @org[:payments], into_unit_id: @org[:engineering])
      end
      assert_refused_before("Payments") do
        call(Operations::OrgGraph::MergeUnit, as: @owner, unit_id: @org[:checkout], into_unit_id: @org[:platform])
      end
      assert_not unit(@org[:payments]).retired?
    end

    should "refuse someone who can't change the unit before looking up the one it merges into" do
      assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::MergeUnit, as: @owner, unit_id: @org[:platform], into_unit_id: SecureRandom.uuid_v7)
      end
    end

    should "merge across structures for an owner of both units who can't change either structure (#521)" do
      group = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        admin = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
        OrgGraph::StructureCommandHandler.new(actor: admin).declare_structure(
          @org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [ group ], top: true } ],
                           conversion: { @org[:squad] => group }, effective_on: "2026-01-05"
        )
      end
      squads_owner = ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
      end
      ledger = own_two_squads(@tenant, @org, squads_owner.person)
      owner = AuthorizationContext.new(user: squads_owner.user, tenant_user: squads_owner, person: squads_owner.person)
      assert_not OrgGraphPolicy.new(owner, :org_graph).edit_structure_of?(unit(@org[:checkout]))

      result = call(Operations::OrgGraph::MergeUnit, as: squads_owner, unit_id: @org[:payments], into_unit_id: ledger,
                                                     effective_on: Date.current.iso8601)

      assert_equal 1, result[:memberships_moved]
      assert unit(@org[:payments]).retired?
      assert_equal [ ledger ], units_of(:dot)
      assert_equal @org[:squad], unit(ledger).level_id
    end

    should "refuse with the aggregate's guard and let a bug surface as itself" do
      assert_guards_refuse_and_bugs_surface do
        call(Operations::OrgGraph::MergeUnit, unit_id: @org[:payments], into_unit_id: @org[:platform])
      end
    end

    should "let a RuntimeError raised before the aggregate surface as itself" do
      assert_bug_before_the_aggregate_surfaces(Operations::OrgGraph::MergeUnit) do
        call(Operations::OrgGraph::MergeUnit, unit_id: @org[:payments], into_unit_id: @org[:platform])
      end
    end
  end

  context "SplitUnit" do
    should "refuse someone who can't change the unit before saying who supplies it, what sits beneath it or who is in it" do
      assert_refused_before("HiBob", "Platform", "Checkout") do
        call(Operations::OrgGraph::SplitUnit, as: @owner, unit_id: @org[:engineering], successor_names: %w[Core Edge])
      end
      assert_refused_before(@org[:cyril].id, "not in") do
        call(Operations::OrgGraph::SplitUnit, as: @owner, unit_id: @org[:platform], successor_names: %w[Core Edge],
                                              placements: { @org[:cyril].id => "Core" })
      end
      assert_equal 4, ActsAsTenant.with_tenant(@tenant) { OrgUnit.count }
    end

    should "refuse an owner who can't add units beside theirs before saying what sits beneath it" do
      assert_refused_before("Payments") do
        call(Operations::OrgGraph::SplitUnit, as: @owner, unit_id: @org[:checkout], successor_names: %w[Core Edge])
      end
      assert_refused_before("Payments") do
        call(Operations::OrgGraph::SplitUnit, as: @stranger, unit_id: @org[:checkout], successor_names: %w[Core Edge])
      end
      assert_not unit(@org[:checkout]).retired?
    end

    should "refuse with the aggregate's guard and let a bug surface as itself" do
      assert_guards_refuse_and_bugs_surface do
        call(Operations::OrgGraph::SplitUnit, unit_id: @org[:platform], successor_names: %w[Core Edge])
      end
    end

    should "refuse with the aggregate's guard and let a bug surface as itself when creating a successor" do
      assert_guards_refuse_and_bugs_surface(from: :create_unit) do
        call(Operations::OrgGraph::SplitUnit, unit_id: @org[:platform], successor_names: %w[Core Edge])
      end
    end

    should "let a RuntimeError raised before the aggregate surface as itself" do
      assert_bug_before_the_aggregate_surfaces(Operations::OrgGraph::SplitUnit) do
        call(Operations::OrgGraph::SplitUnit, unit_id: @org[:platform], successor_names: %w[Core Edge])
      end
    end

    should "let an owner split a unit beneath theirs, naming the successors it has just created" do
      result = call(Operations::OrgGraph::SplitUnit, as: @owner, unit_id: @org[:payments], successor_names: [ "Core", "Edge" ],
                                                     placements: { @org[:dot].id => "Core" }, effective_on: Date.current.iso8601)

      assert unit(@org[:payments]).retired?
      assert_equal %w[Core Edge], result[:successors].map { unit(it[:unit_id]).name }
    end

    should "create the successors beside the unit, move the placed, and leave the rest in no team" do
      with_leaver_in(:platform)
      result = call(Operations::OrgGraph::SplitUnit, unit_id: @org[:platform], successor_names: [ " Core ", "Edge" ],
                                                     placements: { @org[:ada].id => "Core" }, effective_on: "2026-11-02")

      core, edge = result[:successors].map { |successor| unit(successor[:unit_id]) }
      assert_equal [ "Core", "Edge" ], [ core.name, edge.name ]
      assert_equal [ @org[:engineering], @org[:team] ], [ core.parent_id, core.level_id ]
      assert_equal [ 1, [ @org[:brook].id ] ], [ result[:placed], result[:unplaced] ]
      assert unit(@org[:platform]).retired?
      assert_equal [ core.id ], units_of(:ada)
      assert_equal [ @org[:checkout] ], units_of(:brook)

      caused = caused_with(OrgGraph::Events::UnitSucceeded)
      assert_equal 2, caused.count("UnitCreated")
      assert_includes caused, "MembershipMoved"
      assert_includes caused, "MembershipEnded"
    end

    should "learn the successors at the moment it learns the unit's retirement" do
      tick = -> { travel 2.seconds }
      hook = Module.new { define_method(:create_unit) { |*args, **kwargs, &block| super(*args, **kwargs, &block).tap { tick.call } } }
      OrgGraph::StructureCommandHandler.prepend(hook)
      call(Operations::OrgGraph::SplitUnit, unit_id: @org[:platform], successor_names: [ "Core", "Edge" ],
                                            placements: { @org[:ada].id => "Core" }, effective_on: "2026-11-02")

      cause = event_store.read.of_type(OrgGraph::Events::UnitSucceeded).last.metadata[:correlation_id]
      written = event_store.read.to_a.select { |event| event.metadata[:correlation_id] == cause }
      assert_equal 2, written.count { it.is_a?(OrgGraph::Events::UnitCreated) }
      assert_equal 1, written.map(&:timestamp).uniq.size
    ensure
      hook&.send(:define_method, :create_unit) { |*args, **kwargs, &block| super(*args, **kwargs, &block) }
    end

    should "refuse fewer than two successors, a repeated name, a stranger or an unknown successor" do
      [
        { successor_names: [ "Core" ] },
        { successor_names: [ "Core", " Core" ] },
        { successor_names: [ "Core", "core" ] },
        { successor_names: [ "Core", "Edge" ], placements: { @org[:cyril].id => "Core" } },
        { successor_names: [ "Core", "Edge" ], placements: { @org[:ada].id => "Rim" } }
      ].each do |params|
        assert_raises(Operations::Base::ParameterError, params.inspect) do
          call(Operations::OrgGraph::SplitUnit, unit_id: @org[:platform], **params)
        end
      end
      assert_not unit(@org[:platform]).retired?
      assert_equal 4, ActsAsTenant.with_tenant(@tenant) { OrgUnit.count }
    end

    should "refuse a split with placements while the member list is rebuilt, saying to try again" do
      error = while_rebuilding(@tenant, OrgGraph::Projections::Members) do
        assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::SplitUnit, unit_id: @org[:platform], successor_names: [ "Core", "Edge" ],
                                                placements: { @org[:ada].id => "Core" }, effective_on: "2026-11-02")
        end
      end

      assert_equal "The Org Graph is being rebuilt; try again in a minute.", error.message
      assert_not unit(@org[:platform]).retired?
      assert_equal 4, ActsAsTenant.with_tenant(@tenant) { OrgUnit.count }
    end
  end
end
