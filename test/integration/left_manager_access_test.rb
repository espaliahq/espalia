# frozen_string_literal: true

require "test_helper"

# A manager's reach over their line comes from their own account, so once
# the manager has left none of it is left, by web or by MCP.
class LeftManagerAccessTest < ActionDispatch::IntegrationTest
  setup do
    @tenant = create(:tenant)
    @manager_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      @manager = create(:person, tenant: @tenant, email: @manager_user.email, name: "Manager")
      create(:tenant_user, tenant: @tenant, user: @manager_user, person: @manager)
      @report = create(:person, tenant: @tenant, name: "Report", manager: @manager)
      @skip_level = create(:person, tenant: @tenant, name: "Skip Level", manager: @report)

      framework_id = SecureRandom.uuid_v7
      create(:framework_state, framework_id:, name: "Engineering Growth")
      family = create(:framework_role_family, framework_id:, name: "Engineering")
      role = create(:framework_role, role_family_id: family.role_family_id, name: "Software Engineer", code: "E", track: "ic")
      level = create(:framework_level, role_id: role.role_id, ordinal: 2, title: "Mid", code: "E2")
      category = create(:framework_capability_category, framework_id:, name: "Thinking", ordinal: 1)
      @capability = create(:framework_capability, category_id: category.category_id, name: "Critical Thinking")
      create(:framework_capability_role_binding, capability_id: @capability.capability_id, role_id: role.role_id, weight: 1.0)
      create(:framework_behavioural_expectation, capability_id: @capability.capability_id, level_ordinal: 2,
                                                 description: "Synthesises information")

      [ @report, @skip_level ].each do |person|
        PersonDevelopment::CommandHandler.new.assign_to_framework(person.id, framework_id, role.role_id, level.level_id)
      end
      cycle_id = SecureRandom.uuid_v7
      cycles = AssessmentCycles::CommandHandler.new
      cycles.define_cycle(cycle_id, framework_id, "Q1 2026", "regular", 1, defined_by: @manager.id)
      cycles.enroll(cycle_id, @report.id, enrolled_by: @manager.id)
      @assignment = PersonFrameworkAssignment.for_person(@report.id).first
    end

    application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                           scopes: "read write", confidential: false)
    @token = Mcp::AccessToken.create!(application:, resource_owner_id: @manager_user.id, tenant_id: @tenant.id,
                                      scopes: "read write", expires_in: 3600)
  end

  should "read their line's assessment before leaving, and nothing of it after" do
    post user_session_path, params: { user: { email: @manager_user.email, password: "password123" } }
    get assessments_path
    assert_select "body", text: /Report.*Skip Level/m
    get assessment_path(@assignment)
    assert_response :success
    reads.each do |name, arguments|
      answer = call_tool(name, arguments)
      assert answer["result"] && !answer.dig("result", "isError"), "#{name}: #{answer}"
    end

    leave!

    [ assessments_path, assessment_path(@assignment) ].each do |path|
      get path
      assert_redirected_to new_user_session_path
    end
    reads.each do |name, arguments|
      call_tool(name, arguments)
      assert_response :unauthorized, name
    end
  end

  should "not rate or start alignment for their line once they have left" do
    post user_session_path, params: { user: { email: @manager_user.email, password: "password123" } }
    leave!

    post assessment_manager_ratings_path(@assignment),
         params: { rating: { capability_stable_id: @capability.stable_id, level_ordinal: 2, frequency: "occasional" } }
    post assessment_alignment_start_path(@assignment)
    call_tool("assessments_rate_as_manager", { assignment_id: @assignment.id, capability_stable_id: @capability.stable_id,
                                               level_ordinal: 2, frequency: "occasional" })
    assert_response :unauthorized
    call_tool("assessments_start_alignment", { assignment_id: @assignment.id })
    assert_response :unauthorized

    ActsAsTenant.with_tenant(@tenant) do
      assert_not AssessmentLevelRating.where(person_id: @report.id).where.not(manager_rated_frequency: nil).exists?
      assert_nil AssessmentCycleProgress.find_by(person_id: @report.id)&.alignment_started_at
    end
  end

  private

  def leave!
    ActsAsTenant.with_tenant(@tenant) { @manager.update!(status: "inactive") }
  end

  def reads
    on_assignment = { assignment_id: @assignment.id, capability_stable_id: @capability.stable_id }
    [
      [ "assessments_get", { assignment_id: @assignment.id } ],
      [ "assessments_evidence_list", on_assignment ],
      [ "assessments_comments_list", on_assignment ],
      [ "assessments_evidence_requests_list", {} ],
      [ "assessments_recent_activity", {} ],
      [ "assessments_recent_activity", { person_id: @report.id } ]
    ]
  end

  def call_tool(name, arguments)
    post mcp_server_path,
         params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name:, arguments: } }.to_json,
         headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{@token.token}" }
    JSON.parse(response.body) rescue {}
  end
end
