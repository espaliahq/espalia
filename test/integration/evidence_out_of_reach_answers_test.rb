# frozen_string_literal: true

require "test_helper"

# A member who may not request, answer or withdraw evidence gets one answer
# whether the id names a record or nothing, over MCP and on the web.
class EvidenceOutOfReachAnswersTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                            scopes: "read write", confidential: false)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @requestee = create(:person, tenant: @tenant)
      @user = create(:user)
      create(:tenant_user, tenant: @tenant, user: @user, role: :member, person: create(:person, tenant: @tenant, email: @user.email))
      @framework_id = create(:framework_state).framework_id
      @assessee = create(:person, tenant: @tenant)
      PersonDevelopment::CommandHandler.new.assign_to_framework(@assessee.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      @assignment_id = PersonFrameworkAssignment.for_person(@assessee.id).first.id
      @request_id = create(:evidence_request, tenant: @tenant, requester: @admin.person, requestee: @requestee,
                                              person_id: @assessee.id, framework_id: @framework_id).id
      @item_id = create(:evidence_item, tenant: @tenant, author: @admin.person, person_id: @assessee.id, framework_id: @framework_id).id
    end
  end

  should "give a member the same MCP answer for a real and an unknown id, and write nothing" do
    calls = {
      "assessments_request_evidence" => ->(id) { { assignment_id: id, requestee_person_id: @requestee.id, capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 1 } },
      "assessments_respond_to_evidence_request" => ->(id) { { request_id: id, evidence_type: "observation", content: "Ran the retro", valence: EvidenceLink::VALENCES.first } },
      "assessments_withdraw_evidence" => ->(id) { { evidence_id: id, assignment_id: @assignment_id } }
    }
    real = { "assessments_request_evidence" => @assignment_id, "assessments_respond_to_evidence_request" => @request_id,
             "assessments_withdraw_evidence" => @item_id }

    assert_no_difference -> { Rails.configuration.event_store.read.count } do
      calls.each do |tool, arguments|
        known = call_tool(@user, tool, arguments.call(real[tool]))
        unknown = call_tool(@user, tool, arguments.call(SecureRandom.uuid_v7))

        assert_equal -32603, known["code"], tool
        assert_equal known, unknown, tool
      end
    end
  end

  should "give a member the same web answer for a real and an unknown id, and write nothing" do
    sign_in @user
    probes = {
      request: ->(id) { post evidence_requests_path, params: { evidence_request: { assignment_id: id, requestee_person_id: @requestee.id, capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 1 } } },
      respond: ->(id) { post respond_evidence_request_path(id), params: { evidence: { evidence_type: "observation", content: "Ran the retro" } } },
      withdraw: ->(id) { delete evidence_item_path(id) },
      withdraw_on_assessment: ->(id) { delete assessment_evidence_path(@assignment_id, id) }
    }
    real = { request: @assignment_id, respond: @request_id, withdraw: @item_id, withdraw_on_assessment: @item_id }

    assert_no_difference -> { Rails.configuration.event_store.read.count } do
      probes.each do |name, probe|
        known = answer { probe.call(real[name]) }
        unknown = answer { probe.call(SecureRandom.uuid_v7) }

        assert_equal "You are not authorized to perform this action.", known[:alert], name
        assert_equal known, unknown, name
      end
    end
  end

  should "still tell an admin an unknown id is not found" do
    unknown = call_tool(@admin.user, "assessments_withdraw_evidence", { evidence_id: SecureRandom.uuid_v7, assignment_id: @assignment_id })

    assert_equal({ "code" => -32602, "message" => "not found: EvidenceItem" }, unknown.slice("code", "message"))
  end

  private

  def call_tool(user, name, arguments)
    token = Mcp::AccessToken.create!(application: @application, resource_owner_id: user.id, tenant_id: @tenant.id,
                                     scopes: "read write", expires_in: 3600)
    post mcp_server_path,
         params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name:, arguments: } }.to_json,
         headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
    JSON.parse(response.body)["error"]
  end

  def answer
    yield
    result = { status: response.status, location: response.location, alert: flash[:alert] }
    flash.discard
    result
  end
end
