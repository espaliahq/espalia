# frozen_string_literal: true

require "test_helper"

# A member without the right to act on evidence or an evidence request gets
# one answer whether the id names a record or nothing, over MCP and on the web.
class EvidenceOutOfReachAnswersTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  # Every policy query these actions check before their lookup.
  QUERIES = {
    PersonFrameworkAssignment => [ EvidenceRequestPolicy, %i[request?] ],
    EvidenceRequest => [ EvidenceRequestPolicy, %i[respond? decline? nudge? cancel?] ],
    EvidenceItem => [ EvidencePolicy, %i[withdraw? add_link? remove_link? update? edit?] ]
  }.freeze

  setup do
    @tenant = create(:tenant)
    @application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                            scopes: "read write", confidential: false)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @requestee = create(:person, tenant: @tenant)
      @user = create(:user)
      @member = create(:tenant_user, tenant: @tenant, user: @user, role: :member, person: create(:person, tenant: @tenant, email: @user.email))
      @framework_id = create(:framework_state).framework_id
      @manager = create(:person, tenant: @tenant)
      @assessee = create(:person, tenant: @tenant, manager: @manager)
      PersonDevelopment::CommandHandler.new.assign_to_framework(@assessee.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      @assignment_id = PersonFrameworkAssignment.for_person(@assessee.id).first.id
      @request_id = create(:evidence_request, tenant: @tenant, requester: @admin.person, requestee: @requestee,
                                              person_id: @assessee.id, framework_id: @framework_id).id
      item = create(:evidence_item, tenant: @tenant, author: @admin.person, person_id: @assessee.id, framework_id: @framework_id)
      @item_id = item.id
      @suggestion_id = create(:evidence_placement_suggestion, tenant: @tenant, item:).id
      @own_item_id = create(:evidence_item, tenant: @tenant, author: @member.person, person_id: @assessee.id, framework_id: @framework_id).id
      @own_request_id = create(:evidence_request, tenant: @tenant, requester: @admin.person, requestee: @member.person,
                                                  person_id: @assessee.id, framework_id: @framework_id).id
    end
  end

  should "refuse a plain member every one of those queries on a blank record" do
    context = AuthorizationContext.new(user: @user, tenant_user: @member, person: @member.person)

    ActsAsTenant.with_tenant(@tenant) do
      QUERIES.each do |model, (policy, queries)|
        queries.each { |query| assert_not policy.new(context, model.new).public_send(query), "#{policy}##{query}" }
      end
    end
  end

  should "open the edit form to the same callers as before" do
    item = ActsAsTenant.with_tenant(@tenant) do
      create(:evidence_item, tenant: @tenant, author: create(:person, tenant: @tenant), person_id: @assessee.id, framework_id: @framework_id)
    end
    callers = { author: [ item.author, true ], subject: [ @assessee, true ], manager: [ @manager, true ],
                admin: [ @admin.person, false ], member: [ @member.person, false ] }

    ActsAsTenant.with_tenant(@tenant) do
      callers.each do |name, (person, expected)|
        tenant_user = TenantUser.find_by(person:) || create(:tenant_user, tenant: @tenant, person:)
        policy = EvidencePolicy.new(AuthorizationContext.new(user: tenant_user.user, tenant_user:, person:), item)

        assert_equal expected, policy.edit?, name
        assert_equal policy.update? || policy.add_link?, policy.edit?, name
      end
    end
  end

  should "give a member the same MCP answer for a real and an unknown id, and write nothing" do
    assert_no_difference -> { Rails.configuration.event_store.read.count } do
      tool_calls.each do |tool, (real_id, arguments)|
        known = call_tool(@user, tool, arguments.call(real_id))
        unknown = call_tool(@user, tool, arguments.call(SecureRandom.uuid_v7))

        assert_equal(-32603, known["code"], tool)
        assert_equal known, unknown, tool
      end
    end
  end

  should "give a member the same web answer for a real and an unknown id, and write nothing" do
    sign_in @user
    pages = {
      request: [ @assignment_id, ->(id) { post evidence_requests_path, params: { evidence_request: { assignment_id: id, requestee_person_id: @requestee.id, capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 1 } } } ],
      request_form: [ @assignment_id, ->(id) { get evidence_request_modal_path(id) } ],
      request_form_in_frame: [ @assignment_id, ->(id) { get evidence_request_modal_path(id), headers: { "Turbo-Frame" => "evidence-request-modal" } } ],
      request_candidates: [ @assignment_id, ->(id) { get evidence_request_candidates_path(id), params: { capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 1 } } ],
      respond: [ @request_id, ->(id) { post respond_evidence_request_path(id), params: { evidence: { evidence_type: "observation", content: "Ran the retro" } } } ],
      decline: [ @request_id, ->(id) { post decline_evidence_request_path(id), params: { evidence_request: { reason: "Not my area" } } } ],
      nudge: [ @request_id, ->(id) { post nudge_evidence_request_path(id) } ],
      cancel: [ @request_id, ->(id) { delete evidence_request_path(id) } ],
      edit: [ @item_id, ->(id) { patch evidence_item_path(id), params: { evidence: { content: "Ran the retro" } } } ],
      withdraw: [ @item_id, ->(id) { delete evidence_item_path(id) } ],
      withdraw_on_assessment: [ @item_id, ->(id) { delete assessment_evidence_path(@assignment_id, id) } ],
      edit_on_assessment: [ @item_id, ->(id) { patch assessment_evidence_path(@assignment_id, id), params: { evidence: { content: "Ran the retro" } } } ],
      link_on_assessment: [ @item_id, ->(id) { post add_link_assessment_evidence_path(@assignment_id, id), params: { evidence: { capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 1, valence: EvidenceLink::VALENCES.first } } } ],
      unlink_on_assessment: [ @item_id, ->(id) { post remove_link_assessment_evidence_path(@assignment_id, id), params: { evidence: { capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 1 } } } ],
      suggest_again: [ @item_id, ->(id) { post evidence_item_placement_suggestions_path(id) } ],
      accept_suggestion: [ @suggestion_id, ->(id) { post accept_evidence_placement_suggestion_path(id) } ],
      dismiss_suggestion: [ @suggestion_id, ->(id) { post dismiss_evidence_placement_suggestion_path(id) } ],
      edit_form: [ @item_id, ->(id) { get evidence_modal_path(mode: "edit", evidence_id: id), headers: { "Turbo-Frame" => "evidence-modal" } } ],
      respond_form: [ @request_id, ->(id) { get evidence_modal_path(mode: "respond", request_id: id), headers: { "Turbo-Frame" => "evidence-modal" } } ],
      save_named_item: [ @item_id, ->(id) { patch evidence_item_path(@own_item_id), params: { evidence: { evidence_id: id, desired_links: [] } } } ],
      save_named_request: [ @request_id, ->(id) { post respond_evidence_request_path(@own_request_id), params: { evidence: { request_id: id, evidence_type: "observation", content: "Ran the retro" } } } ],
      save_item_on_assessment: [ @item_id, ->(id) { post save_assessment_evidence_index_path(@assignment_id), params: { evidence: { evidence_id: id, desired_links: [] } } } ],
      save_request_on_assessment: [ @request_id, ->(id) { post save_assessment_evidence_index_path(@assignment_id), params: { evidence: { request_id: id, evidence_type: "observation", content: "Ran the retro" } } } ]
    }

    assert_no_difference -> { Rails.configuration.event_store.read.count } do
      pages.each do |name, (real_id, page)|
        known = answer { page.call(real_id) }
        unknown = answer { page.call(SecureRandom.uuid_v7) }

        assert_includes [ 302, 200 ], known[:status], name
        assert_equal known, unknown, name
      end
    end
  end

  should "tell an admin an unknown id is not found where their right does not rest on the record" do
    tool_calls.each do |tool, (_real_id, arguments)|
      unknown = call_tool(@admin.user, tool, arguments.call(SecureRandom.uuid_v7))
      expected = { "assessments_request_evidence" => "not found: PersonFrameworkAssignment",
                   "assessments_nudge_evidence_request" => "not found: EvidenceRequest",
                   "assessments_cancel_evidence_request" => "not found: EvidenceRequest",
                   "assessments_withdraw_evidence" => "not found: EvidenceItem" }[tool]

      if expected
        assert_equal({ "code" => -32602, "message" => expected }, unknown.slice("code", "message"), tool)
      else
        assert_equal(-32603, unknown["code"], tool)
      end
    end
  end

  private

  def tool_calls
    cell = -> { { capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 1 } }
    {
      "assessments_request_evidence" => [ @assignment_id, ->(id) { { assignment_id: id, requestee_person_id: @requestee.id, **cell.call } } ],
      "assessments_respond_to_evidence_request" => [ @request_id, ->(id) { { request_id: id, evidence_type: "observation", content: "Ran the retro", valence: EvidenceLink::VALENCES.first } } ],
      "assessments_decline_evidence_request" => [ @request_id, ->(id) { { request_id: id, reason: "Not my area" } } ],
      "assessments_nudge_evidence_request" => [ @request_id, ->(id) { { request_id: id } } ],
      "assessments_cancel_evidence_request" => [ @request_id, ->(id) { { request_id: id } } ],
      "assessments_add_evidence_link" => [ @item_id, ->(id) { { evidence_id: id, assignment_id: @assignment_id, valence: EvidenceLink::VALENCES.first, **cell.call } } ],
      "assessments_withdraw_evidence" => [ @item_id, ->(id) { { evidence_id: id, assignment_id: @assignment_id } } ],
      "assessments_remove_evidence_link" => [ @item_id, ->(id) { { evidence_id: id, assignment_id: @assignment_id, **cell.call } } ],
      "assessments_set_evidence_link_valence" => [ @item_id, ->(id) { { evidence_id: id, assignment_id: @assignment_id, valence: EvidenceLink::VALENCES.first, **cell.call } } ],
      "assessments_update_evidence" => [ @item_id, ->(id) { { evidence_id: id, assignment_id: @assignment_id, evidence_type: "observation", content: "Ran the retro" } } ],
      "assessments_accept_evidence_suggestion" => [ @suggestion_id, ->(id) { { suggestion_id: id } } ],
      "assessments_dismiss_evidence_suggestion" => [ @suggestion_id, ->(id) { { suggestion_id: id } } ],
      "assessments_evidence_suggestions_list" => [ @item_id, ->(id) { { assignment_id: @assignment_id, evidence_id: id } } ]
    }
  end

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
    result[:body] = response.body unless response.redirect?
    flash.discard
    result
  end
end
