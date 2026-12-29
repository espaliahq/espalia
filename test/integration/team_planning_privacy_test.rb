# frozen_string_literal: true

require "test_helper"

# A plan holds pay and notes, so only its members may reach it. This walks
# every Team Planning tool as each kind of outsider and asserts each gets
# nothing: a plan they aren't in reads as an unknown id, a list leaves it
# out, and nothing is written. A new tool joins the walk on its own.
class TeamPlanningPrivacyTest < ActiveSupport::TestCase
  setup do
    travel_to Time.utc(2026, 12, 1, 9)
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @editor = account(role: :member, team_planner: true)
    @viewer = account(role: :member)
    @plan_id = call(Operations::TeamPlanning::CreatePlan, @editor, name: "Pay review 2027", base_on: "2026-11-14")[:plan_id]
    call(Operations::TeamPlanning::AddPlanMember, @editor, plan_id: @plan_id, person_id: @viewer.person.id, role: "viewer")
    @scenario_id = call(Operations::TeamPlanning::ForkScenario, @editor, plan_id: @plan_id, relation: "then", name: "Q1",
                                                                         ends_on: "2027-03-31")[:scenario_id]
  end

  teardown { ActsAsTenant.current_tenant = nil }

  UNIT_ID = "0193a1b2-0000-7000-8000-000000000001"

  OPERATIONS = -> { Operations::Registry.all.select { it.name.start_with?("Operations::TeamPlanning::") } }

  should "walk at least the plan tools 1.2 ships" do
    names = OPERATIONS.call.map { Operations::Registry.tool_name_for(it) }
    assert_includes names, "team_planning_plan_members"
    assert_includes names, "team_planning_delete_frozen_plan"
  end

  should "give a tenant admin, an Org Graph editor, a planner, a global admin and a plain member nothing from a plan they aren't in" do
    outsiders.each do |who, context|
      OPERATIONS.call.each do |operation|
        tool = Operations::Registry.tool_name_for(operation)
        before = stream_size

        if operation.parameters.key?(:plan_id)
          error = assert_raises(Operations::Base::ParameterError, "#{tool} as #{who}") { operation.call(context:, params: params_for(operation)) }
          assert_equal "No such plan", error.message, "#{tool} as #{who}"
        else
          begin
            output = operation.call(context:, params: params_for(operation)).to_json
            assert_not_includes output, @plan_id, "#{tool} as #{who} names the plan"
            assert_not_includes output, "Pay review", "#{tool} as #{who} shows the plan's name"
          rescue Pundit::NotAuthorizedError
            nil
          end
        end
        assert_equal before, stream_size, "#{tool} as #{who} wrote to the plan"
      end
    end
  end

  should "keep an archived plan out of every outsider's list, whichever plans they ask for" do
    call(Operations::TeamPlanning::ArchivePlan, @editor, plan_id: @plan_id)

    outsiders.each do |who, context|
      %w[live archived all].each do |state|
        plans = Operations::TeamPlanning::Plans.call(context:, params: { state: })[:plans]
        assert_not_includes plans.pluck(:plan_id), @plan_id, "#{who} asking for #{state}"
      end
    end
  end

  should "read as an unknown id to a viewer for every change but leaving" do
    context = context_for(@viewer)
    OPERATIONS.call.select { it.parameters.key?(:plan_id) && it.category != :read }.each do |operation|
      next if operation == Operations::TeamPlanning::RemovePlanMember

      error = assert_raises(Operations::Base::ParameterError, operation.name) { operation.call(context:, params: params_for(operation)) }
      assert_equal "No such plan", error.message, operation.name
    end
  end

  should "open every plan read to its members, so the walk above refuses for the right reason" do
    [ @editor, @viewer ].each do |member|
      OPERATIONS.call.select { it.parameters.key?(:plan_id) && it.category == :read }.each do |operation|
        # The units a plan may widen to are for its editors, who alone may widen it.
        if operation == Operations::TeamPlanning::CoverableUnits && member == @viewer
          assert_raises(Operations::Base::ParameterError) { operation.call(context: context_for(member), params: params_for(operation)) }
          next
        end
        # The walk's step is open, and a step's outcome reads only once it closes:
        # "walk a closed step's outcome as every other read" below covers it.
        if operation == Operations::TeamPlanning::StepOutcome
          error = assert_raises(Operations::Base::ParameterError) { operation.call(context: context_for(member), params: params_for(operation)) }
          assert_equal TeamPlanning::StepOutcome::NOT_CLOSED, error.message
          next
        end

        assert_includes operation.call(context: context_for(member), params: params_for(operation)).to_json, @plan_id
      end
    end
  end

  should "walk a closed step's outcome as every other read, on a plan scoped to a unit and on the whole organisation" do
    operation = Operations::TeamPlanning::StepOutcome
    travel_to Time.utc(2027, 4, 2, 9)
    call(Operations::TeamPlanning::CloseStep, @editor, plan_id: @plan_id, scenario_id: @scenario_id)

    [ nil, scoped_unit ].each do |unit_id|
      call(Operations::TeamPlanning::SetPlanScope, @editor, plan_id: @plan_id, unit_ids: [ unit_id ].compact)
      before = stream_size

      outsiders.each do |who, context|
        error = assert_raises(Operations::Base::ParameterError, who) { operation.call(context:, params: params_for(operation)) }
        assert_equal "No such plan", error.message, who
      end
      [ @editor, @viewer ].each do |member|
        output = operation.call(context: context_for(member), params: params_for(operation))
        assert_includes output.to_json, @plan_id
        assert_equal [ unit_id ].compact, output[:units].pluck(:unit_id) if unit_id
      end
      assert_equal before, stream_size
    end
  end

  should "shut a member out the moment they leave" do
    @viewer.person.update!(status: "inactive")
    assert_shut_out(@viewer)
  end

  should "shut a member out the moment they are forgotten, though still active" do
    @viewer.person.update_columns(forgotten_at: Time.current, name: "Former member")
    assert_equal "active", @viewer.person.reload.status
    assert_shut_out(@viewer)
  end

  private

  def assert_shut_out(account)
    assert_raises(Operations::Base::ParameterError) do
      Operations::TeamPlanning::PlanMembers.call(context: context_for(account), params: { plan_id: @plan_id })
    end
    assert_empty Operations::TeamPlanning::Plans.call(context: context_for(account), params: {})[:plans]
  end

  def scoped_unit
    structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    level_id, unit_id = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    structure.define_taxonomy([ { level_id:, name: "Department" } ], effective_on: "2026-01-01")
    structure.create_unit(unit_id, "Payments", level_id:, effective_on: "2026-01-01")
    unit_id
  end

  def outsiders
    person = -> { create(:person, tenant: @tenant) }
    {
      "a tenant admin" => context_for(account(role: :admin, person: person.call)),
      "an Org Graph editor" => context_for(account(role: :member, org_graph_editor: true, person: person.call)),
      "a planner" => context_for(account(role: :member, team_planner: true, person: person.call)),
      "a global admin" => context_for(account(role: :member, person: person.call, global_admin: true)),
      "a member" => context_for(account(role: :member, person: person.call))
    }
  end

  def params_for(operation)
    values = { plan_id: @plan_id, name: "Taken over", description: "Taken over", person_id: @viewer.person.id, role: "editor", reason: "Curious",
               base_on: "2026-11-14", scenario_id: @scenario_id, parent_id: @scenario_id, relation: "instead",
               ends_on: "2027-04-30", position_id: SecureRandom.uuid_v7, role_id: SecureRandom.uuid_v7,
               level_id: SecureRandom.uuid_v7, unit_id: SecureRandom.uuid_v7, fte: 1, basis: "new", predecessor_ids: [ UNIT_ID ],
               successor_ids: [ UNIT_ID ], unit_ids: [],
               placements: [ { unit_id: SecureRandom.uuid_v7, allocation: 1 } ], subject_id: @plan_id, facet: "rule:headcount_cap",
               rule: "capacity_model", level: "4", label: "Payments lead", field: "fte", value: "1", amount: "1",
               from_unit_id: "unassigned", to_unit_id: "unassigned", event_id: SecureRandom.uuid, event_ids: [ SecureRandom.uuid ],
               budget_line_id: SecureRandom.uuid_v7, starts_on: "2026-12-01", origin: "new", head_count: "1",
               currency: "AUD", period: "year", choice: "plan", draws: [ { budget_line_id: SecureRandom.uuid_v7 } ], direction: "later",
               csv: "person,amount,currency,period
" }
    values[:basis] = "full_time" if [ Operations::TeamPlanning::SetActualPay, Operations::TeamPlanning::UploadActualPay ].include?(operation)
    values[:value] = {} if operation == Operations::TeamPlanning::SetRule
    values[:facet] = "departure" if operation == Operations::TeamPlanning::MoveChange
    values.delete(:unit_id) if operation.category == :read
    operation.exactly_one_groups.each { values.except!(*it.names.drop(1)) }
    values.slice(*operation.parameters.keys)
  end

  def stream_size = Rails.configuration.event_store.read.stream(EventStreamNaming.plan_stream(@plan_id)).count

  def account(role:, person: create(:person, tenant: @tenant), global_admin: false, **grants)
    create(:tenant_user, tenant: @tenant, user: create(:user, global_admin:), role:, person:, **grants)
  end

  def context_for(account) = AuthorizationContext.new(user: account.user, tenant_user: account, person: account.person)

  def call(operation, account, **params) = operation.call(context: context_for(account), params:)
end
