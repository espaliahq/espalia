# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::CreateUnitTest < ActiveSupport::TestCase
  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @system = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @today = Date.new(2026, 11, 1)
    travel_to Time.zone.parse("2026-11-10 09:00")
    @tribe, @squad, @pod, @group, @stream = Array.new(5) { SecureRandom.uuid_v7 }
    as_tenant do
      @system.define_taxonomy([ { level_id: @tribe, name: "Tribe" }, { level_id: @squad, name: "Squad" }, { level_id: @pod, name: "Pod" } ],
                              effective_on: @today)
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
      @member = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
    end
    @payments = system_unit("Payments", @tribe)
  end

  should "create a unit beneath a parent, typed and dated, and return it" do
    created = call(name: " Ledger ", level_id: @squad, parent_id: @payments, effective_on: (@today + 2).iso8601)

    unit = as_tenant { OrgUnit.find(created[:unit_id]) }
    assert_equal [ "Ledger", @payments, @squad, ESPALIA ], [ unit.name, unit.parent_id, unit.level_id, unit.provider ]
    assert_equal({ unit_id: unit.id, name: "Ledger", parent_id: @payments, level_id: @squad, effective_on: (@today + 2).iso8601 }, created)
  end

  should "create a unit at the top when parent_id is omitted, from today by default" do
    created = call(name: "Retail", level_id: @tribe)

    unit = as_tenant { OrgUnit.find(created[:unit_id]) }
    assert_nil unit.parent_id
    assert_equal Date.current.iso8601, created[:effective_on]
  end

  should "refuse the command's refusals as parameter errors" do
    as_tenant { @system.set_kind_parents(@pod, parent_ids: [ @squad ], top: false, effective_on: @today) }

    assert_raises(Operations::Base::ParameterError) { call(name: "Ledger", level_id: @pod, parent_id: @payments) }
    assert_raises(Operations::Base::ParameterError) { call(name: "Ledger", level_id: SecureRandom.uuid_v7, parent_id: @payments) }
    error = assert_raises(Operations::Base::ParameterError) { call(name: "  ", level_id: @squad, parent_id: @payments) }
    assert_equal "name can't be blank", error.message
    error = assert_raises(Operations::Base::ParameterError) { call(name: "Ledger", level_id: "squad") }
    assert_equal 'level_id must be a UUID, got "squad"', error.message
  end

  should "name a retired parent" do
    as_tenant { @system.retire_unit(@payments, effective_on: @today + 1) }

    error = assert_raises(Operations::Base::ParameterError) { call(name: "Ledger", level_id: @squad, parent_id: @payments) }
    assert_equal "Parent unit is retired", error.message
  end

  should "refuse a member who can't open the Units view alike for a live parent, an unknown one and the top" do
    messages = [ @payments, SecureRandom.uuid_v7, nil ].map do |parent_id|
      assert_raises(OrgGraph::Authorization::Refused) { call(as: @member, name: "Ledger", level_id: @squad, parent_id:) }.message
    end

    assert_equal [ OrgGraph::Authorization::UNITS_REFUSAL ], messages.uniq
  end

  should "let a parent's owner create beneath it, but not at the top" do
    owner = owner_of(@payments)

    assert call(as: owner, name: "Ledger", level_id: @squad, parent_id: @payments)[:unit_id]
    assert_raises(OrgGraph::Authorization::Refused) { call(as: owner, name: "Retail", level_id: @tribe) }
    assert_equal [ "Ledger", "Payments" ], as_tenant { OrgUnit.order(:name).pluck(:name) }
  end

  should "check the right to the top again under the structure's lock, refusing an admin demoted mid-call" do
    context = context_of(@admin)
    reread = context.method(:reread)
    demoting = -> { @admin.update!(role: :member) && reread.call }

    assert_raises(OrgGraph::Authorization::Refused) do
      context.stub(:reread, demoting) do
        as_tenant { Operations::OrgGraph::CreateUnit.call(context:, params: { name: "Retail", level_id: @tribe }) }
      end
    end
    assert_equal [ "Payments" ], as_tenant { OrgUnit.pluck(:name) }
  end

  context "across a withdrawal" do
    setup do
      as_tenant do
        admin = OrgGraph::StructureCommandHandler.new(actor: context_of(@admin))
        admin.declare_structure(@payments, levels: groups_and_streams, conversion: {}, effective_on: @today + 1)
        admin.withdraw_structure(@payments, conversion: { @group => @squad }, effective_on: @today + 3)
      end
    end

    should "type the unit by each day's rules and return the withdrawn type" do
      created = call(name: "Fold", level_id: @group, withdrawn_level_id: @squad, parent_id: @payments, effective_on: (@today + 2).iso8601)

      assert_equal @squad, created[:withdrawn_level_id]
      structure = as_tenant { OrgGraph::Repository.new.load_structure }
      assert_equal [ @group, @squad ], [ @today + 2, @today + 3 ].map { structure.send(:kind_on, created[:unit_id], it.iso8601) }
    end

    should "refuse a creation across the withdrawal with no withdrawn type, or a withdrawn type the days don't hold" do
      assert_raises(Operations::Base::ParameterError) { call(name: "Fold", level_id: @group, parent_id: @payments, effective_on: (@today + 2).iso8601) }
      assert_raises(Operations::Base::ParameterError) do
        call(name: "Fold", level_id: @group, withdrawn_level_id: @stream, parent_id: @payments, effective_on: (@today + 2).iso8601)
      end
      assert_equal [ "Payments" ], as_tenant { OrgUnit.pluck(:name) }
    end
  end

  private

  ESPALIA = OrgGraph::Taxonomy::ESPALIA

  def call(as: @admin, **params)
    as_tenant { Operations::OrgGraph::CreateUnit.call(context: context_of(as), params: params.compact) }
  end

  def context_of(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def owner_of(unit_id)
    as_tenant do
      person = create(:person, tenant: @tenant)
      OrgGraph::CommandHandler.new(actor: SYSTEM).record_person(person.id, provider: "espalia", effective_on: @today.iso8601,
                                                                           employment_status: "employed")
      @system.add_unit_owner(unit_id, person.id, effective_on: @today)
      create(:tenant_user, tenant: @tenant, role: :member, person:)
    end
  end

  def groups_and_streams
    [ { level_id: @group, name: "Group", parent_level_ids: [], top: true },
      { level_id: @stream, name: "Stream", parent_level_ids: [ @group ], top: false } ]
  end

  def system_unit(name, level_id, parent_id: nil)
    unit_id = SecureRandom.uuid_v7
    as_tenant { @system.create_unit(unit_id, name, level_id:, parent_id:, effective_on: @today) }
    unit_id
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
