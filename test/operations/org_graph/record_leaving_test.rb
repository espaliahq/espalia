# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::RecordLeavingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include McpRequestCredentialsHelpers

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    in_tenant do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @editor = create(:tenant_user, tenant: @tenant, org_graph_editor: true, person: create(:person, tenant: @tenant))
    end
  end

  should "mark someone as left, today by default, and back again" do
    assert_equal({ person_id: @org[:brook].id, status: "left", effective_on: @tenant.today.iso8601, changed: true },
                 call(Operations::OrgGraph::RecordLeaving, { person_id: @org[:brook].id }))
    assert_equal "inactive", @org[:brook].reload.status

    result = call(Operations::OrgGraph::RecordReturn, { person_id: @org[:brook].id, effective_on: @tenant.today.iso8601 })

    assert_equal "returned", result[:status]
    assert_equal "active", @org[:brook].reload.status
  end

  should "let an Org Graph editor mark someone as left" do
    call(Operations::OrgGraph::RecordLeaving, { person_id: @org[:brook].id }, as: @editor)

    assert_equal "inactive", @org[:brook].reload.status
  end

  should "give the handler's reason as a parameter error" do
    error = assert_raises(Operations::Base::ParameterError) do
      call(Operations::OrgGraph::RecordReturn, { person_id: @org[:brook].id })
    end

    assert_equal "They haven't left", error.message
  end

  should "refuse to return someone whose leaving the Org Graph doesn't hold, and over MCP wait for approval" do
    gone = in_tenant { create(:person, tenant: @tenant, status: "inactive") }
    words = "Their leaving isn't held in the Org Graph, so it can't be undone here"

    error = assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::RecordReturn, { person_id: gone.id }) }
    assert_equal words, error.message

    assert_waits_for_approval(@admin, "org_graph_record_return", gone)
    assert_equal "inactive", gone.reload.status
  end

  should "refuse to mark as left someone the Org Graph would have to record but can't, and over MCP wait for approval" do
    gone = in_tenant { create(:person, tenant: @tenant, status: "inactive") }
    carried = in_tenant { create(:person, tenant: @tenant, external_id: "bob-carried", hris_source: "hibob") }

    { gone => "Their leaving isn't held in the Org Graph, so it can't be changed here",
      carried => "They aren't in the Org Graph yet; their next sync records them" }.each do |person, words|
      error = assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::RecordLeaving, { person_id: person.id }) }
      assert_equal words, error.message
      assert_waits_for_approval(@admin, "org_graph_record_leaving", person)
    end
  end

  should "return the leaving the Org Graph holds after a first leaving, a correction and a repeat" do
    leaver = in_tenant { create(:person, tenant: @tenant) }
    in_tenant do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .record_person(leaver.id, provider: "espalia", effective_on: Date.current.iso8601,
                                                        employment_status: "left", left_on: (Date.current - 20).iso8601)
    end
    held = ->(person) { in_tenant { OrgGraph::Repository.new.load_person(person.id) }.left_on.iso8601 }

    first = call(Operations::OrgGraph::RecordLeaving, { person_id: @org[:brook].id, effective_on: (Date.current - 3).iso8601 })
    assert_equal({ status: "left", effective_on: held.(@org[:brook]), changed: true }, first.slice(:status, :effective_on, :changed))

    corrected = call(Operations::OrgGraph::RecordLeaving, { person_id: leaver.id, effective_on: (Date.current - 5).iso8601 })
    assert_equal({ effective_on: (Date.current - 5).iso8601, changed: true }, corrected.slice(:effective_on, :changed))
    assert_equal held.(leaver), corrected[:effective_on]

    repeat = call(Operations::OrgGraph::RecordLeaving, { person_id: leaver.id, effective_on: (Date.current - 5).iso8601 })
    assert_equal({ effective_on: held.(leaver), changed: false, note: "Already marked as left on #{held.(leaver)}; nothing changed" },
                 repeat.slice(:effective_on, :changed, :note))
  end

  context "someone with admin access" do
    setup do
      in_tenant { @other_admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    end

    should "be marked by an admin, refused to an editor by both operations, and over MCP wait for approval" do
      words = "Only a tenant admin can mark someone with admin access as left or returned"
      id = @other_admin.person.id

      [ Operations::OrgGraph::RecordLeaving, Operations::OrgGraph::RecordReturn ].each do |operation|
        assert_equal words, assert_raises(Pundit::NotAuthorizedError) { call(operation, { person_id: id }, as: @editor) }.message
      end
      %w[org_graph_record_leaving org_graph_record_return].each do |tool|
        assert_waits_for_approval(@editor, tool, @other_admin.person)
      end
      assert_equal "active", @other_admin.person.reload.status

      call(Operations::OrgGraph::RecordLeaving, { person_id: id })
      assert_equal "inactive", @other_admin.person.reload.status
    end
  end

  should "refuse marking yourself either way, as your own person or a login with no person carrying their address" do
    in_tenant { @org[:brook].update!(email: "brook@example.com") }
    stray = in_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "brook@example.com")) }

    [ [ @admin, @admin.person ], [ stray, @org[:brook] ] ].each do |actor, person|
      error = assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::RecordLeaving, { person_id: person.id }, as: actor) }
      assert_equal "You can't mark yourself as left", error.message
    end

    call(Operations::OrgGraph::RecordLeaving, { person_id: @org[:brook].id })
    platform = in_tenant { create(:tenant_user, tenant: @tenant, person: @org[:brook], user: create(:user, global_admin: true)) }
    error = assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::RecordReturn, { person_id: @org[:brook].id }, as: platform) }
    assert_equal "You can't mark yourself as returned", error.message
    assert_raises(Pundit::NotAuthorizedError) { call(Operations::OrgGraph::RecordReturn, { person_id: @org[:brook].id }, as: stray.reload) }
    assert_equal "inactive", @org[:brook].reload.status
  end

  should "refuse a date that isn't one" do
    assert_raises(Operations::Base::ParameterError, match: /effective_on must be a date/) do
      call(Operations::OrgGraph::RecordLeaving, { person_id: @org[:brook].id, effective_on: "soon" })
    end
  end

  context "a unit owner and a manager who are neither admin nor editor" do
    setup do
      in_tenant do
        @owner = create(:tenant_user, tenant: @tenant, person: owner_of(:platform))
        @manager = create(:tenant_user, tenant: @tenant, person: manager_of(:brook))
      end
    end

    should "be refused by both operations, in the same words for a real id, an admin's and an unknown one" do
      messages = [ @owner, @manager ].product([ Operations::OrgGraph::RecordLeaving, Operations::OrgGraph::RecordReturn ],
                                             [ @org[:brook].id, @admin.person.id, SecureRandom.uuid_v7 ]).map do |actor, operation, id|
        assert_raises(Pundit::NotAuthorizedError) { call(operation, { person_id: id }, as: actor) }.message
      end

      assert_equal 1, messages.uniq.size
      assert_equal "active", @org[:brook].reload.status
    end

    should "wait for approval over MCP in the same words for a real id, an admin's and an unknown one" do
      [ @owner, @manager ].product(%w[org_graph_record_leaving org_graph_record_return]).each do |actor, tool|
        responses = [ @org[:brook].id, @admin.person.id, SecureRandom.uuid_v7 ].map do |id|
          without_approval_specifics(wait_for_approval(actor, tool, id))
        end

        assert_equal 1, responses.uniq.size, responses.uniq.join("\n")
      end
      assert_equal "active", @org[:brook].reload.status
      assert_equal "active", @admin.person.reload.status
    end
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def call(operation, params, as: @admin) = in_tenant { operation.call(context: context_for(as), params:) }

  def assert_waits_for_approval(actor, tool, person)
    status = person.reload.status
    wait_for_approval(actor, tool, person.id)
    assert_equal status, person.reload.status
  end

  def wait_for_approval(actor, tool, person_id)
    payload = { "jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
                "params" => { "name" => tool, "arguments" => { "person_id" => person_id } } }

    response = assert_difference -> { Mcp::PendingApproval.count }, 1 do
      in_tenant do
        as_mcp_call_by(actor.user, mcp_client, tenant: @tenant) do
          Mcp::RequestHandler.new(context: context_for(actor), scopes: %w[read write], client_application_id: mcp_client.id).call(payload)
        end
      end
    end

    assert_match(/Approval required/, response.dig(:result, :content, 0, :text))
    response
  end

  def without_approval_specifics(response)
    approval = Mcp::PendingApproval.order(:created_at).last
    response.to_json.gsub(approval.id.to_s, "APPROVAL").gsub(approval.expires_at.iso8601, "EXPIRY")
  end

  def mcp_client
    @mcp_client ||= Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read write", confidential: false)
  end

  def owner_of(unit)
    person = create(:person, tenant: @tenant)
    OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).add_unit_owner(@org[unit], person.id, effective_on: Date.current)
    person
  end

  def manager_of(person)
    manager = create(:person, tenant: @tenant)
    OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                            .change_manager(@org[person].id, manager.id, provider: "espalia", effective_on: Date.current)
    @org[person].update_columns(manager_id: manager.id)
    manager
  end
end
