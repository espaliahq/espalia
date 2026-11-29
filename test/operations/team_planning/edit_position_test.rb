# frozen_string_literal: true

require "test_helper"

class Operations::TeamPlanning::EditPositionTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  setup do
    @tenant = create(:tenant)
    handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @payments = SecureRandom.uuid_v7
    @growth = SecureRandom.uuid_v7
    level = SecureRandom.uuid_v7

    travel_to Time.utc(2026, 2, 1, 9)
    ActsAsTenant.with_tenant(@tenant) do
      @editor = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @viewer = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
      @bo = create(:person, tenant: @tenant, name: "Bo Reyes")
      @cy = create(:person, tenant: @tenant, name: "Cy Loner")
      @designer = create(:framework_role, tenant: @tenant, name: "Designer")
      @d1 = create(:framework_level, tenant: @tenant, role_id: @designer.role_id, ordinal: 1, title: "Designer I")
      @engineer = create(:framework_role, tenant: @tenant, name: "Software Engineer")
      @e2 = create(:framework_level, tenant: @tenant, role_id: @engineer.role_id, ordinal: 2, title: "Engineer II")
      structure.define_taxonomy([ { level_id: level, name: "Squad" } ], effective_on: "2026-01-01")
      structure.create_unit(@payments, "Payments", level_id: level, effective_on: "2026-01-01")
      structure.create_unit(@growth, "Growth", level_id: level, effective_on: "2026-01-01")
      handler.record_person(@bo.id, **ESPALIA, effective_on: "2026-01-02", employment_status: "employed")
      handler.set_membership(@bo.id, @payments, **ESPALIA, effective_on: "2026-01-02", allocation: 1)
      handler.record_person(@cy.id, **ESPALIA, effective_on: "2026-01-02", employment_status: "employed")
      handler.change_manager(@cy.id, @bo.id, **ESPALIA, effective_on: "2026-01-02")
    end
    @plan_id = call(Operations::TeamPlanning::CreatePlan, name: "Next year", base_on: "2026-03-02")[:plan_id]
    call(Operations::TeamPlanning::AddPlanMember, plan_id: @plan_id, person_id: @viewer.person_id, role: "viewer")
    @q1 = call(Operations::TeamPlanning::ForkScenario, plan_id: @plan_id, relation: "then", name: "Q1", ends_on: "2026-06-30")[:scenario_id]
    @position = call(Operations::TeamPlanning::SetPosition, plan_id: @plan_id, scenario_id: @q1, role_id: @engineer.role_id,
                                                            level_id: @e2.level_id, unit_id: @payments, fte: 0.5, basis: "backfill",
                                                            cost_centre: "Platform")[:position_id]
  end

  def call(operation, as: @editor, **params)
    ActsAsTenant.with_tenant(@tenant) do
      operation.call(context: AuthorizationContext.new(user: as.user, tenant_user: as, person: as.person), params:)
    end
  end

  def edit(as: @editor, scenario_id: @q1, **params)
    call(Operations::TeamPlanning::EditPosition, as:, plan_id: @plan_id, scenario_id:, position_id: @position, **params)
  end

  def position(as: @editor)
    call(Operations::TeamPlanning::ScenarioMap, as:, plan_id: @plan_id, scenario_id: @q1)[:positions].find { it[:position_id] == @position }
  end

  def fields(as: @editor) = position(as:).values_at(:role_id, :level_id, :unit_id, :fte, :basis, :cost_centre).tap { it[3] = it[3].to_f }

  def refusal(**params) = assert_raises(Operations::Base::ParameterError) { edit(**params) }.message

  def open_seat(**params)
    call(Operations::TeamPlanning::SetPosition, plan_id: @plan_id, scenario_id: @q1, role_id: @engineer.role_id, level_id: @e2.level_id,
                                                unit_id: @growth, fte: 1, **params)
  end

  should "refuse to open a new seat with no target start, saying what to add" do
    message = assert_raises(Operations::Base::ParameterError) { open_seat(basis: "new") }.message

    assert_equal Operations::TeamPlanning::SetPosition::UNDATED, message
    assert_match(/Give the seat a target start/, message)
    assert_equal "2026-05-01", open_seat(basis: "new", target_start: "2026-05-01")[:target_start]
  end

  should "ask a seat on hold for a target start too, as the hold changes its spend, not when its head counts" do
    assert_equal Operations::TeamPlanning::SetPosition::UNDATED,
                 assert_raises(Operations::Base::ParameterError) { open_seat(basis: "new", hiring_status: "on_hold") }.message
    assert_equal %w[on_hold 2026-05-01], open_seat(basis: "new", hiring_status: "on_hold", target_start: "2026-05-01")
                                           .values_at(:hiring_status, :target_start)

    edit(basis: "new", target_start: "2026-05-01")
    assert_equal Operations::TeamPlanning::SetPosition::UNDATED, refusal(hiring_status: "on_hold", target_start: nil)
  end

  should "let a backfill wait for its leaver's leaving date, while its basis stays backfill" do
    assert_nil open_seat(basis: "backfill")[:target_start]

    edit(fte: 0.8)
    assert_nil position[:target_start]
    assert_equal Operations::TeamPlanning::SetPosition::UNDATED, refusal(basis: "new")
    assert_equal "backfill", position[:basis]

    edit(basis: "new", target_start: "2026-05-01")
    assert_equal [ "new", "2026-05-01" ], position.values_at(:basis, :target_start)
  end

  should "refuse to clear the target start of a new seat" do
    edit(basis: "new", target_start: "2026-05-01")

    assert_equal Operations::TeamPlanning::SetPosition::UNDATED, refusal(target_start: nil)
  end

  should "ask an undated seat from before the rule for a date at its next edit, and leave it alone until then" do
    @position = call(UndatedSeat, plan_id: @plan_id, scenario_id: @q1, role_id: @engineer.role_id, level_id: @e2.level_id,
                                  unit_id: @growth, fte: 1, basis: "new")[:position_id]
    assert_nil position[:target_start]

    assert_equal Operations::TeamPlanning::SetPosition::UNDATED, refusal(fte: 0.5)
    edit(fte: 0.5, target_start: "2026-05-01")
    assert_equal "2026-05-01", position[:target_start]
  end

  should "move an undated seat from before the rule without asking for a date" do
    @position = call(UndatedSeat, plan_id: @plan_id, scenario_id: @q1, role_id: @engineer.role_id, level_id: @e2.level_id,
                                  unit_id: @growth, fte: 1, basis: "new")[:position_id]

    call(Operations::TeamPlanning::MovePosition, plan_id: @plan_id, scenario_id: @q1, position_id: @position, to_unit_id: @payments)
    assert_equal [ @payments, nil ], position.values_at(:unit_id, :target_start)
    assert_equal Operations::TeamPlanning::SetPosition::UNDATED, refusal(unit_id: @growth, fte: 0.5)
  end

  should "take a new seat's start from a dated leaver it replaces" do
    call(Operations::TeamPlanning::SetDeparture, plan_id: @plan_id, scenario_id: @q1, person_id: @bo.id, position_id: @position,
                                                 leaves_on: "2026-04-30")

    edit(basis: "new")
    assert_equal [ "new", nil ], position.values_at(:basis, :target_start)
  end

  def undated_items(scenario_id = @q1)
    call(Operations::TeamPlanning::Attention, plan_id: @plan_id, scenario_id:)[:items].select { it[:check] == "undated_seats" }
  end

  def undated_reasons(position_id = @position, scenario_id = @q1) = undated_items(scenario_id).select { it[:subject_id] == position_id }.map { it[:reason] }

  def leave(person = @bo, position_id: @position, **leaves_on)
    call(Operations::TeamPlanning::SetDeparture, plan_id: @plan_id, scenario_id: @q1, person_id: person.id, position_id:, **leaves_on)
  end

  should "let a new seat wait for a linked leaver with no leaving date, so an edit without a date goes through" do
    leave

    edit(basis: "new")
    assert_equal [ "new", nil ], position.values_at(:basis, :target_start)
    assert_equal [ "Waiting for a leaving date" ], undated_reasons
  end

  should "let a backfill wait for a linked leaver with no leaving date too" do
    leave

    edit(fte: 0.8)
    assert_nil position[:target_start]
    assert_equal [ "Waiting for a leaving date" ], undated_reasons
  end

  should "accept an undated edit to a backfill nobody is linked to yet, and list it as having no target start" do
    edit(fte: 0.8)

    assert_nil position[:target_start]
    assert_equal [ "No target start" ], undated_reasons
  end

  def part_time(person, fte)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .change_employment(person.id, fte:, employment_type: "permanent", **ESPALIA, effective_on: "2026-01-02")
    end
  end

  should "let a seat a part-time leaver is linked to wait, the leaver's part waiting and the rest with no target start" do
    part_time(@bo, 0.5)
    seat = call(UndatedSeat, plan_id: @plan_id, scenario_id: @q1, role_id: @engineer.role_id, level_id: @e2.level_id,
                             unit_id: @growth, fte: 1, basis: "new")[:position_id]
    leave(position_id: seat)

    call(Operations::TeamPlanning::EditPosition, plan_id: @plan_id, scenario_id: @q1, position_id: seat, fte: 0.9)
    assert_equal [ "No target start", "Waiting for a leaving date" ], undated_reasons(seat).sort
  end

  def q2 = @q2 ||= call(Operations::TeamPlanning::ForkScenario, plan_id: @plan_id, parent_id: @q1, relation: "then", name: "Q2",
                                                                 ends_on: "2026-09-30")[:scenario_id]

  should "stop exempting a seat once its leaver has gone, so raising it in the next step needs a date" do
    part_time(@bo, 0.5)
    seat = call(UndatedSeat, plan_id: @plan_id, scenario_id: @q1, role_id: @engineer.role_id, level_id: @e2.level_id,
                             unit_id: @growth, fte: 0.5, basis: "new")[:position_id]
    leave(position_id: seat)
    raise_seat = ->(**params) { call(Operations::TeamPlanning::EditPosition, plan_id: @plan_id, scenario_id: q2, position_id: seat, fte: 1, **params) }

    assert_equal Operations::TeamPlanning::SetPosition::UNDATED, assert_raises(Operations::Base::ParameterError) { raise_seat.call }.message
    raise_seat.call(target_start: "2026-08-01")
    assert_empty undated_reasons(seat, q2)
  end

  should "never refuse a seat the check calls waiting, and list every seat it refuses for a date as having no target start" do
    refused = []
    [ 1, 0.5 ].product(%w[new backfill], [ nil, :dateless, :dated, :gone ], [ nil, "2026-05-01" ]).each do |leaver_fte, basis, leaver, target_start|
      part_time(@bo, leaver_fte)
      seat = call(UndatedSeat, plan_id: @plan_id, scenario_id: @q1, role_id: @engineer.role_id, level_id: @e2.level_id,
                               unit_id: @growth, fte: 1, basis:, target_start:)[:position_id]
      leave(position_id: seat, **(leaver == :dated ? { leaves_on: "2026-04-30" } : {})) if leaver
      step = leaver == :gone ? q2 : @q1
      reasons = undated_reasons(seat, step)
      label = [ leaver_fte, basis, leaver, target_start ].inspect

      begin
        call(Operations::TeamPlanning::EditPosition, plan_id: @plan_id, scenario_id: step, position_id: seat, fte: 0.9)
      rescue Operations::Base::ParameterError => e
        assert_equal Operations::TeamPlanning::SetPosition::UNDATED, e.message, label
        refused << label
        assert_includes reasons, "No target start", "#{label} is refused, so the check must list it"
      end
      assert_not_includes refused, label, "#{label} waits, so the write must let it through" if reasons.include?("Waiting for a leaving date")
      call(Operations::TeamPlanning::ClearChange, plan_id: @plan_id, scenario_id: @q1, subject_id: @bo.id, facet: TeamPlanning::Events::DepartureSet.facet) if leaver
    end

    assert_equal [ [ 1, "new", nil, nil ], [ 0.5, "new", nil, nil ], [ 0.5, "new", :gone, nil ] ].map(&:inspect), refused
  end

  should "change only the fields it is given, so two edits in turn both stay" do
    edit(fte: 0.8)
    edit(role_id: @designer.role_id, level_id: @d1.level_id)

    assert_equal [ @designer.role_id, @d1.level_id, @payments, 0.8, "backfill", "Platform" ], fields
  end

  should "keep an omitted cost centre, and clear one given as null or empty" do
    edit(basis: "new", target_start: "2026-05-01")
    assert_equal "Platform", position[:cost_centre]

    edit(cost_centre: nil)
    assert_nil position[:cost_centre]
    edit(cost_centre: "Ledger")
    edit(cost_centre: "")
    assert_nil position[:cost_centre]
    assert_equal [ @engineer.role_id, @e2.level_id, @payments, 0.5, "new", nil ], fields
  end

  should "return what SetPosition returns, and write one change" do
    result = edit(unit_id: @growth)

    assert_equal({ plan_id: @plan_id, scenario_id: @q1, position_id: @position, role_id: @engineer.role_id, level_id: @e2.level_id,
                   unit_id: @growth, fte: 0.5, basis: "backfill", cost_centre: "Platform", hiring_status: "not_started", target_start: nil,
                   budget: "committed" }, result)
  end

  should "keep a hiring status and target start an edit leaves out" do
    edit(hiring_status: "offer_accepted", target_start: "2026-05-04")
    edit(fte: 0.8)
    edit(unit_id: @growth)

    assert_equal [ "offer_accepted", "2026-05-04", 0.8, @growth ], position.values_at(:hiring_status, :target_start, :fte, :unit_id)
  end

  should "clear a target start and hiring status given as null" do
    edit(hiring_status: "recruiting", target_start: "2026-05-04")
    edit(target_start: nil)
    assert_equal [ "recruiting", nil ], position.values_at(:hiring_status, :target_start)

    edit(hiring_status: nil)
    assert_equal "not_started", position[:hiring_status]
  end

  should "refuse an accepted offer with no target start, given or kept" do
    assert_equal "An accepted offer needs a target start", refusal(hiring_status: "offer_accepted")

    edit(hiring_status: "offer_accepted", target_start: "2026-05-04")
    assert_equal "An accepted offer needs a target start", refusal(target_start: nil)
    assert_equal [ "offer_accepted", "2026-05-04" ], position.values_at(:hiring_status, :target_start)
  end

  should "check what it writes as SetPosition does" do
    assert_equal "That level belongs to another role", refusal(role_id: @designer.role_id)
    assert_match "FTE", refusal(fte: 1.5)
    assert_match "missing required parameter: fte", refusal(fte: nil)
    assert_equal [ @engineer.role_id, @e2.level_id, @payments, 0.5, "backfill", "Platform" ], fields
  end

  should "refuse a unit outside the plan's scope" do
    call(Operations::TeamPlanning::SetPlanScope, plan_id: @plan_id, unit_ids: [ @payments ])

    assert_equal "This position is outside the units this plan covers. Place it in one of its units first.", refusal(unit_id: @growth)
  end

  should "refuse a viewer and an unknown position" do
    assert_equal "No such plan", refusal(as: @viewer, fte: 0.8)
    assert_equal "This scenario has no such position",
                 assert_raises(Operations::Base::ParameterError) {
                   call(Operations::TeamPlanning::EditPosition, plan_id: @plan_id, scenario_id: @q1, position_id: SecureRandom.uuid_v7, fte: 0.8)
                 }.message
  end

  should "keep the cost centre for an editor without the see-pay right" do
    planner = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    call(Operations::TeamPlanning::AddPlanMember, plan_id: @plan_id, person_id: planner.person_id, role: "editor")
    edit(as: planner, fte: 0.8)

    assert_equal [ "Platform", 0.8 ], [ position(as: planner)[:cost_centre], position(as: planner)[:fte].to_f ]
  end
end
