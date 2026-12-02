# frozen_string_literal: true

require "test_helper"

# A caller without the right to change a membership or a unit's owners reads
# one refusal over MCP, whoever the person id names: from the call itself, or
# from the approval page for a tool that waits there.
class OrgGraphMembershipRefusalMcpTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                            scopes: "read write", confidential: false)
    ActsAsTenant.with_tenant(@tenant) do
      @member = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
      @owner = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant, name: "Gil Ostrom"))
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .add_unit_owner(@org[:checkout], @owner.person.id, effective_on: "2026-01-05")
    end
    @unknown = SecureRandom.uuid
  end

  should "give someone who may open no unit the same refusal for a colleague, a leaver and an unknown id" do
    person_fact = OrgGraph::PersonAggregate.confirmable_facts.excluding(OrgGraph::FactConfirmation::MEMBERSHIP).first
    calls = {
      "org_graph_add_member" => { unit_id: @org[:platform] },
      "org_graph_move_member" => { from_unit_id: @org[:checkout], unit_id: @org[:payments] },
      "org_graph_remove_member" => { unit_id: @org[:checkout] },
      "org_graph_confirm_fact" => { fact: OrgGraph::FactConfirmation::MEMBERSHIP, unit_id: @org[:checkout] },
      "org_graph_add_unit_owner" => { unit_id: @org[:checkout] },
      "org_graph_remove_unit_owner" => { unit_id: @org[:checkout] }
    }
    calls["org_graph_move_member (same unit)"] = { from_unit_id: @org[:checkout], unit_id: @org[:checkout] }
    calls["org_graph_confirm_fact (person fact)"] = { fact: person_fact }

    before = Rails.configuration.event_store.read.count
    calls.each do |label, arguments|
      messages = [ @org[:brook].id, @org[:faye].id, @unknown ].map do |person_id|
        refusal(@member, label.split.first, arguments.merge(person_id:))
      end

      assert_equal 1, messages.uniq.size, "#{label}: #{messages.inspect}"
      [ "Brook Tamsin", "Faye Lumen", "names no person" ].each { assert_not_includes messages.first, it, label }
    end
    assert_equal before, Rails.configuration.event_store.read.count
  end

  should "give a unit's owner the same refusal elsewhere for a leaver and an unknown id" do
    arguments = { from_unit_id: @org[:platform], unit_id: @org[:payments] }
    messages = [ @org[:faye].id, @unknown ].map { refusal(@owner, "org_graph_move_member", arguments.merge(person_id: it)) }

    assert_equal 1, messages.uniq.size, messages.inspect
    assert_includes messages.first, "that person's manager chain"
  end

  private

  def refusal(caller, tool, arguments)
    token = Mcp::AccessToken.create!(application: @application, resource_owner_id: caller.user_id, tenant_id: @tenant.id,
                                     scopes: "read write", expires_in: 3600)
    post mcp_server_path,
         params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: } }.to_json,
         headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
    assert_response :success
    body = JSON.parse(response.body)
    approval_id = body.dig("result", "meta", "approvalId")
    return refused_on_approval(caller, Mcp::PendingApproval.find(approval_id)) if approval_id

    assert_equal(-32603, body.dig("error", "code"), "#{tool}: #{body.to_json}")
    message = body.dig("error", "message")
    assert message.start_with?("not authorized: "), "#{tool}: #{message}"
    message.delete_prefix("not authorized: ")
  end

  def refused_on_approval(caller, approval)
    sign_in caller.user
    post approve_mcp_approval_path(approval)

    assert_redirected_to mcp_approval_path(approval)
    assert_not_equal "approved", approval.reload.status
    assert flash[:alert].present?, "no refusal for #{approval.operation_class}"
    flash[:alert]
  end
end
