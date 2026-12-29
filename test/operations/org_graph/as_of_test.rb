# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::AsOfTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    handler = OrgGraph::CommandHandler.new(actor: SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @departments, @squads = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    @engineering, @payments, @platform, @sales = Array.new(4) { SecureRandom.uuid_v7 }

    travel_to Time.zone.parse("2026-02-01 09:00")
    as_tenant do
      @ada, @grace = create_list(:person, 2, tenant: @tenant)
      structure.define_taxonomy([ { level_id: @departments, name: "Department" }, { level_id: @squads, name: "Squad" } ],
        effective_on: "2026-01-01")
      structure.create_unit(@engineering, "Engineering", level_id: @departments, effective_on: "2026-01-01")
      structure.create_unit(@sales, "Sales", level_id: @departments, effective_on: "2026-01-01")
      structure.create_unit(@payments, "Payments", level_id: @squads, parent_id: @engineering, effective_on: "2026-01-01")
      structure.create_unit(@platform, "Platform", level_id: @squads, parent_id: @engineering, effective_on: "2026-01-01")
      [ [ @ada, @payments ], [ @grace, @sales ] ].each do |person, unit|
        handler.record_person(person.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "employed", title: "Engineer")
        handler.set_membership(person.id, unit, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
      end

      user = create(:user)
      @context = AuthorizationContext.new(user:, tenant_user: create(:tenant_user, user:, tenant: @tenant, org_graph_editor: true), person: nil)
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def call(**params) = as_tenant { Operations::OrgGraph::AsOf.call(context: @context, params:) }

  should "return the unit types with the rules they had on the date" do
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
        .set_kind_parents(@squads, parent_ids: [ @departments ], top: false, effective_on: "2026-02-01")
    end

    before, after = [ "2026-01-15", "2026-02-15" ].map { |date| call(date:)[:kinds].index_by { it[:id] } }

    assert_equal [ "Department", "espalia", [], true ], before[@departments].values_at(:name, :provider, :parent_ids, :top)
    assert_equal [ [ @departments ], true ], before[@squads].values_at(:parent_ids, :top)
    assert_equal [ [ @departments ], false ], after[@squads].values_at(:parent_ids, :top)
  end

  should "summarise the units with their member counts by default" do
    result = call(date: "2026-02-15")

    assert_equal [ "2026-02-15", nil, 2 ], result.values_at(:date, :known_on, :people_count)
    assert_equal({ "Engineering" => 0, "Payments" => 1, "Platform" => 0, "Sales" => 1 },
                 result[:units].to_h { [ it[:name], it[:member_count] ] })
    assert_equal @engineering, result[:units].find { it[:id] == @payments }[:parent_id]
    assert_not result.key?(:people)
  end

  should "add people and memberships in full mode, by id" do
    result = call(date: "2026-02-15", mode: "full")

    assert_equal [ @ada.id, @grace.id ].sort, result[:people].map { it[:id] }
    assert_equal "Engineer", result[:people].first[:title]
    assert_equal [ [ @ada.id, @payments ] ], result[:memberships].select { it[:unit_id] == @payments }.map { it.values_at(:person_id, :unit_id) }
    assert_not_includes result.to_s, @ada.name
  end

  should "narrow to a unit and the units under it" do
    result = call(date: "2026-02-15", mode: "full", unit_id: @engineering)

    assert_equal %w[Engineering Payments Platform], result[:units].map { it[:name] }
    assert_equal [ @ada.id ], result[:people].map { it[:id] }
    assert_equal 1, result[:people_count]
  end

  should "hold a retired unit and its members up to its last day, and after it once the retirement is changed back" do
    travel_to Time.zone.parse("2026-03-10 09:00")
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "retire-payments").retire_unit(@payments, effective_on: "2026-03-01")
    end
    members = ->(date) { call(date:)[:units].to_h { [ it[:name], it[:member_count] ] }["Payments"] }

    assert_equal [ 1, 1, nil ], [ members.("2026-02-28"), members.("2026-03-01"), members.("2026-03-02") ]

    as_tenant { OrgGraph::ChangeBackHandler.new(actor: @context).change_back_group("retire-payments") }

    assert_equal [ 1, 1, 1 ], [ members.("2026-02-28"), members.("2026-03-01"), members.("2026-03-02") ]
  end

  should "refuse a unit not live on the date, and a malformed date" do
    assert_raises(Operations::Base::ParameterError) { call(date: "2025-12-31", unit_id: @engineering) }
    assert_raises(Operations::Base::ParameterError) { call(date: "2026-02-30") }
    assert_raises(Operations::Base::ParameterError) { call(date: "15/02/2026") }
  end

  should "pass known_on through" do
    assert_equal "2026-02-01", call(date: "2026-02-15", known_on: "2026-02-01")[:known_on]
  end

  should "refuse someone outside the tenant" do
    @context = AuthorizationContext.new(user: create(:user), tenant_user: nil, person: nil)

    assert_raises(Pundit::NotAuthorizedError) { call(date: "2026-02-15") }
  end

  context "a structure command that writes to people" do
    setup do
      tick = -> { travel 2.seconds }
      @hook = Module.new { define_method(:with_person) { |*args, **kwargs, &block| tick.call.then { super(*args, **kwargs, &block) } } }
      OrgGraph::Repository.prepend(@hook)
    end

    teardown { @hook.send(:define_method, :with_person) { |*args, **kwargs, &block| super(*args, **kwargs, &block) } }

    should "hold a changed-back retirement's members as known on the day it was changed back" do
      travel_to Time.zone.parse("2026-03-10 09:00")
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "retire-payments").retire_unit(@payments, effective_on: "2026-03-01")
      end
      travel_to Time.zone.parse("2026-03-10 23:59:59")
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: @context).change_back_group("retire-payments") }
      payments = ->(known_on) { call(date: "2026-03-02", known_on:)[:units].find { it[:id] == @payments }&.slice(:name, :member_count) }

      assert_equal({ name: "Payments", member_count: 1 }, payments.("2026-03-11"))
      assert_equal({ name: "Payments", member_count: 1 }, payments.("2026-03-10"))
    end

    should "learn a retirement and its members' leaving at one time, under the cause it had" do
      written = written_during do
        as_tenant { OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "retire-payments").retire_unit(@payments, effective_on: "2026-03-01") }
      end

      assert_equal [ OrgGraph::Events::UnitRetired, OrgGraph::Events::MembershipEnded ], written.map(&:class)
      assert_equal 1, written.map(&:timestamp).uniq.size
      assert_equal [ "retire-payments" ], written.map { it.metadata[:correlation_id] }.uniq
      assert_equal written.first.event_id, written.last.metadata[:causation_id]
    end

    should "learn a merge and its members' moves at one time, under the approval's cause" do
      written = written_during { succeed([ @payments ], [ @platform ]) }

      assert_includes written.map(&:class), OrgGraph::Events::MembershipMoved
      assert_equal 1, written.map(&:timestamp).uniq.size
      assert_equal [ "approval-1" ], written.map { it.metadata[:correlation_id] }.uniq
    end

    should "learn a split, its placements and the leaving of those it doesn't place at one time" do
      as_tenant { OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@grace.id, @payments, **ESPALIA, effective_on: "2026-02-01") }
      written = written_during { succeed([ @payments ], [ @platform, @sales ], placements: { @ada.id => @platform }) }

      assert_includes written.map(&:class), OrgGraph::Events::MembershipMoved
      assert_includes written.map(&:class), OrgGraph::Events::MembershipEnded
      assert_equal 1, written.map(&:timestamp).uniq.size
      assert_equal [ "approval-1" ], written.map { it.metadata[:correlation_id] }.uniq
    end
  end

  def succeed(predecessor_ids, successor_ids, placements: {})
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "approval-1")
        .apply_succession(SecureRandom.uuid_v7, predecessor_ids:, successor_ids:, placements:, effective_on: "2026-03-01")
    end
  end

  def written_during
    store = Rails.configuration.event_store
    before = store.read.to_a.map(&:event_id)
    yield
    store.read.to_a.reject { before.include?(it.event_id) }
  end
end
