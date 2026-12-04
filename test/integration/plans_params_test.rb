# frozen_string_literal: true

require "test_helper"

# A plan's pages read each query value as one plain string
# ([#735](https://github.com/espaliahq/espalia/issues/735)). A nested
# or repeated one reads as absent, so the page loads as though it were never
# sent.
class PlansParamsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  POISONS = [ { x: "y" }, [ "zz9" ] ].freeze

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @user = user = create(:user)
      person = create(:person, tenant: @tenant, name: "Erin Editor", email: user.email)
      account = create(:tenant_user, tenant: @tenant, user:, person:, team_planner: true)
      context = AuthorizationContext.new(user:, tenant_user: account, person:)
      @plan_id = Operations::TeamPlanning::CreatePlan.call(context:, params: { name: "Next year", base_on: "2026-11-14" })[:plan_id]
      @q1 = Operations::TeamPlanning::ForkScenario.call(context:, params: { plan_id: @plan_id, relation: "then", name: "Q1 hires",
                                                                            ends_on: "2027-03-31" })[:scenario_id]
      sign_in user
    end
  end

  # @param keys [Array<Symbol, String>] the query values the page reads
  # @param frame [Boolean] whether to ask as a Turbo Frame
  def self.page(name, keys, frame: false, &path)
    should "load #{name} as though a nested or repeated #{keys.join(', ')} were never sent" do
      keys.product(POISONS).each do |key, value|
        get instance_exec(&path), params: { key => value }, headers: frame ? { "Turbo-Frame" => "figures" } : {}
        assert_response :success, "#{name} with #{key}=#{value.inspect}"
      end
    end
  end

  page("the plans", %i[state]) { plans_path }
  page("a plan", [ :removed_page, Views::Plans::ShowView::PANEL_URL_KEY ]) { plan_path(@plan_id) }
  page("the map", %i[scenario]) { map_plan_path(@plan_id) }
  page("the timeline", %i[scenario step]) { timeline_plan_path(@plan_id) }
  page("the timeline's figures", %i[scenario step layout], frame: true) { timeline_figures_plan_path(@plan_id) }
  page("the changes", %i[scenario]) { changes_plan_path(@plan_id) }
  page("the checks", %i[scenario]) { checks_plan_path(@plan_id) }
  page("the budget", %i[scenario]) { budget_plan_path(@plan_id) }
  page("a step's dates", %i[from map_scenario]) { dates_plan_path(@plan_id, scenario_id: @q1) }

  should "answer a new budget line with a nested or repeated scenario as though none were named" do
    get new_budget_line_plan_path(@plan_id)
    absent = response.status
    %i[scenario scenario_id].product(POISONS).each do |key, value|
      sign_in @user
      get new_budget_line_plan_path(@plan_id), params: { key => value }
      assert_equal absent, response.status, "#{key}=#{value.inspect}"
    end
  end

  should "send the timeline's figures, asked outside a frame, to the timeline as though no step were named" do
    POISONS.each do |value|
      get timeline_figures_plan_path(@plan_id), params: { scenario: value, step: value }
      assert_redirected_to timeline_plan_path(@plan_id, scenario: @q1)
    end
  end

  should "return a saved note to the changes as though no scenario were shown" do
    POISONS.each do |value|
      patch plan_note_path(@plan_id, SecureRandom.uuid_v7), params: { note: { scenario_id: @q1, text: "Agreed" }, shown: value }
      assert_redirected_to changes_plan_path(@plan_id)
    end
  end
end
