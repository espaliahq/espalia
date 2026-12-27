# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# Membership writes read `org_units`, which a structure rebuild replays, so
# each refuses until the rebuild ends.
class Operations::OrgGraph::MembershipRebuildTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include RebuildLock

  REBUILDING = ProjectionVersion::Rebuilding.new.message

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
    end
  end

  def call(operation, **params)
    ActsAsTenant.with_tenant(@tenant) do
      operation.call(context: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person), params:)
    end
  end

  def as(context, operation, **params)
    ActsAsTenant.with_tenant(@tenant) { operation.call(context:, params:) }
  end

  def handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  def membership(person, key)
    ActsAsTenant.with_tenant(@tenant) { OrgMembership.find_by(person_id: @org[person].id, unit_id: @org[key]) }
  end

  # The rebuild's lock, held before it has reset anything, so every unit still reads as before.
  def holding_structure_lock
    rebuild = rebuild_connection
    rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.lock_key(OrgGraph::Projections::Structure::PROJECTION_NAME)})")
    yield
  ensure
    finish_rebuild(rebuild, nil)
  end

  should "refuse adding, removing or moving a member while the structure is rebuilt, then allow each" do
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      writes = [
        -> { call(Operations::OrgGraph::AddMember, unit_id: @org[:platform], person_id: @org[:ezra].id) },
        -> { call(Operations::OrgGraph::RemoveMember, person_id: @org[:cyril].id, unit_id: @org[:checkout]) },
        -> { call(Operations::OrgGraph::MoveMember, person_id: @org[:cyril].id, from_unit_id: @org[:checkout], unit_id: @org[:platform]) }
      ]
      writes.each do |write|
        assert_equal REBUILDING, assert_raises(Operations::Base::ParameterError) { write.call }.message
      end
    end
    replay(@tenant, OrgGraph::Projections::Structure)

    call(Operations::OrgGraph::AddMember, unit_id: @org[:platform], person_id: @org[:ezra].id)
    assert membership(:ezra, :platform)
  end

  should "refuse a member write as the rebuild while a unit reads as retired or unowned, part replayed" do
    owner = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant)) }
    ledger = own_two_squads(@tenant, @org, owner.person)
    as_owner = AuthorizationContext.new(user: owner.user, tenant_user: owner, person: owner.person)

    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) do
        OrgUnitOwner.where(unit_id: [ @org[:payments], ledger ]).delete_all
        OrgUnit.where(id: @org[:platform]).update_all(retired_on: Date.current)
      end
      writes = [
        -> { call(Operations::OrgGraph::AddMember, unit_id: @org[:platform], person_id: @org[:ezra].id) },
        -> { as(as_owner, Operations::OrgGraph::AddMember, unit_id: @org[:payments], person_id: @org[:ezra].id) },
        -> { as(as_owner, Operations::OrgGraph::RemoveMember, person_id: @org[:dot].id, unit_id: @org[:payments]) },
        -> { as(as_owner, Operations::OrgGraph::MoveMember, person_id: @org[:dot].id, from_unit_id: @org[:payments], unit_id: ledger) }
      ]
      writes.each do |write|
        assert_equal REBUILDING, assert_raises(Operations::Base::ParameterError) { write.call }.message
      end
    end
  end

  should "let an admin confirm a fact that reads no unit while the structure is rebuilt" do
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      assert_nothing_raised { call(Operations::OrgGraph::ConfirmFact, person_id: @org[:ezra].id, fact: "level") }
    end
  end

  should "give a unit owner confirming a person fact the rebuild's message, not a pass around the gate" do
    owner = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant)) }
    own_two_squads(@tenant, @org, owner.person)
    context = AuthorizationContext.new(user: owner.user, tenant_user: owner, person: owner.person)

    error = while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      assert_raises(Operations::Base::RebuildingError) { as(context, Operations::OrgGraph::ConfirmFact, person_id: @org[:ezra].id, fact: "level") }
    end
    assert_equal REBUILDING, error.message

    refusal = assert_raises(OrgGraph::Authorization::Refused) { as(context, Operations::OrgGraph::ConfirmFact, person_id: @org[:ezra].id, fact: "level") }
    assert_equal OrgGraph::Authorization::UNITS_REFUSAL, refusal.message

    replay(@tenant, OrgGraph::Projections::Structure)
    refusal = assert_raises(OrgGraph::Authorization::Refused) { as(context, Operations::OrgGraph::ConfirmFact, person_id: @org[:ezra].id, fact: "level") }
    assert_equal "Only a tenant admin or an Org Graph editor can change people's facts", refusal.message
  end

  should "let an admin record a leaving during a structure rebuild, since it reads no unit" do
    @tenant.update!(org_graph_people_projected_at: Time.current)
    result = while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      call(Operations::OrgGraph::RecordLeaving, person_id: @org[:brook].id, effective_on: (@tenant.today - 1).iso8601)
    end
    assert_equal [ "left", true ], result.values_at(:status, :changed)
    assert_equal "inactive", @org[:brook].reload.status
  end

  should "let an Org Graph editor confirm a person fact outside a rebuild, as before" do
    editor = ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant))
    end
    context = AuthorizationContext.new(user: editor.user, tenant_user: editor, person: editor.person)
    result = as(context, Operations::OrgGraph::ConfirmFact, person_id: @org[:ezra].id, fact: "level")
    assert_equal "level", result[:fact]
  end

  # A rebuild that starts once the first read has passed, as the person's lock is taken.
  class RebuildAtPersonLock < SimpleDelegator
    def initialize(repository, &start) = super(repository).tap { @start = start }

    def with_person(...)
      @start.call
      __getobj__.with_person(...)
    end
  end

  should "refuse each membership write under the person's lock when a rebuild starts after the first read" do
    rebuild = rebuild_connection
    key = ProjectionVersion.lock_key(OrgGraph::Projections::Structure::PROJECTION_NAME)
    started = RebuildAtPersonLock.new(OrgGraph::Repository.new) { rebuild.exec("SELECT pg_advisory_lock(#{key})") }
    late = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, repository: started)
    writes = [
      -> { late.set_membership(@org[:ezra].id, @org[:platform], provider: "espalia", effective_on: "2026-01-05") },
      -> { late.end_membership(@org[:cyril].id, @org[:checkout], provider: "espalia", effective_on: "2026-01-05") },
      -> { late.move_membership(@org[:cyril].id, @org[:checkout], @org[:platform], effective_on: "2026-01-05") },
      -> { late.confirm_fact(@org[:cyril].id, OrgGraph::FactConfirmation::MEMBERSHIP, unit_id: @org[:checkout]) }
    ]
    writes.each do |write|
      assert_raises(ProjectionVersion::Rebuilding) { ActsAsTenant.with_tenant(@tenant) { write.call } }
      rebuild.exec("SELECT pg_advisory_unlock(#{key})")
    end

    assert_nil membership(:ezra, :platform)
    assert membership(:cyril, :checkout)
  ensure
    finish_rebuild(rebuild, nil)
  end

  should "refuse each membership write before the person's lock while a rebuild holds the structure" do
    holding_structure_lock do
      writes = [
        -> { handler.set_membership(@org[:ezra].id, @org[:platform], provider: "espalia", effective_on: "2026-01-05") },
        -> { handler.end_membership(@org[:cyril].id, @org[:checkout], provider: "espalia", effective_on: "2026-01-05") },
        -> { handler.move_membership(@org[:cyril].id, @org[:checkout], @org[:platform], effective_on: "2026-01-05") },
        -> { handler.confirm_fact(@org[:cyril].id, OrgGraph::FactConfirmation::MEMBERSHIP, unit_id: @org[:checkout]) }
      ]
      writes.each do |write|
        assert_raises(ProjectionVersion::Rebuilding) { ActsAsTenant.with_tenant(@tenant) { write.call } }
      end
    end

    assert_nil membership(:ezra, :platform)
    assert membership(:cyril, :checkout)
  end

  should "refuse each membership write reaching the handler without the operation while the units are not replayed" do
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      writes = [
        -> { handler.set_membership(@org[:ezra].id, @org[:platform], provider: "espalia", effective_on: "2026-01-05") },
        -> { handler.end_membership(@org[:cyril].id, @org[:checkout], provider: "espalia", effective_on: "2026-01-05") },
        -> { handler.move_membership(@org[:cyril].id, @org[:checkout], @org[:platform], effective_on: "2026-01-05") },
        -> { handler.confirm_fact(@org[:cyril].id, OrgGraph::FactConfirmation::MEMBERSHIP, unit_id: @org[:checkout]) }
      ]
      writes.each do |write|
        assert_raises(ProjectionVersion::Rebuilding) { ActsAsTenant.with_tenant(@tenant) { write.call } }
      end
    end
  end

  should "refuse a unit owner's membership write as the rebuild while the unit is back but its owners are not" do
    owner = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant)) }
    ledger = own_two_squads(@tenant, @org, owner.person)
    as_owner = OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: owner.user, tenant_user: owner, person: owner.person))

    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], ledger ]).delete_all }
      writes = [
        -> { as_owner.set_membership(@org[:ezra].id, @org[:payments], provider: "espalia", effective_on: Date.current) },
        -> { as_owner.end_membership(@org[:dot].id, @org[:payments], provider: "espalia", effective_on: Date.current) },
        -> { as_owner.move_membership(@org[:dot].id, @org[:payments], ledger, effective_on: Date.current) }
      ]
      writes.each do |write|
        assert_raises(ProjectionVersion::Rebuilding) { ActsAsTenant.with_tenant(@tenant) { write.call } }
      end
    end
  end

  should "refuse a unit owner's membership write as the rebuild, never as not allowed" do
    owner = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant)) }
    ledger = own_two_squads(@tenant, @org, owner.person)
    as_owner = OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: owner.user, tenant_user: owner, person: owner.person))

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      writes = [
        -> { as_owner.set_membership(@org[:ezra].id, @org[:payments], provider: "espalia", effective_on: Date.current) },
        -> { as_owner.end_membership(@org[:dot].id, @org[:payments], provider: "espalia", effective_on: Date.current) },
        -> { as_owner.move_membership(@org[:dot].id, @org[:payments], ledger, effective_on: Date.current) }
      ]
      writes.each do |write|
        assert_raises(ProjectionVersion::Rebuilding) { ActsAsTenant.with_tenant(@tenant) { write.call } }
      end
    end
  end
end
