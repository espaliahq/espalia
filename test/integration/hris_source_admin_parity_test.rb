# frozen_string_literal: true

require "test_helper"

# Choosing where a fact or a level comes from, and reading the HRIS fields to
# choose from, is for tenant admins on every route: the web, the operations,
# MCP and the command handler. An Org Graph editor is refused on each.
class HrisSourceAdminParityTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  FIELD = Hris::Field.new(id: "work.customColumns.column_centre", name: "Cost centre code", kind: :text, category: "work", field_type: "text")

  FakeAdapter = Struct.new(:unused) do
    include Hris::FieldRows

    def provider_name = "hibob"
    include Hris::SelectableField

    def catalogue_id(field_id) = field_id
    def field_catalogue = [ FIELD ]
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @application = Mcp::Application.create!(name: "Test MCP Client", redirect_uri: "https://client.example/callback",
                                            scopes: "read write", confidential: false)
    as_tenant do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @editor = create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant))
      @region = SecureRandom.uuid_v7
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .define_taxonomy([ { level_id: @region, name: "Region" } ], effective_on: "2026-01-01")
    end
  end

  should "refuse an Org Graph editor every route to choosing a source" do
    assert_routes_refused(@editor)
    assert_unchanged
  end

  should "let a tenant admin take every route" do
    assert_routes_taken(@admin)
  end

  private

  def assert_routes_refused(account)
    sign_in account.user
    Hris::BaseAdapter.stub(:for, FakeAdapter.new) do
      get tenant_org_graph_settings_fact_field_path("cost_centre")
      assert_redirected_to root_path, "the fact's field list"
      get tenant_org_graph_settings_level_field_path(@region)
      assert_redirected_to root_path, "the level's field list"
    end
    patch tenant_org_graph_settings_fact_provider_path("cost_centre"), params: { provider: "hibob", fields: { cost_centre: FIELD.id } }
    assert_redirected_to root_path, "the fact's source"
    patch tenant_org_graph_settings_level_provider_path(@region), params: { provider: "hibob", field: FIELD.id }
    assert_redirected_to root_path, "the level's source"

    as_tenant do
      assert_raises(Pundit::NotAuthorizedError) { call(Operations::OrgGraph::SetFactProvider, account, **fact_params) }
      assert_raises(Pundit::NotAuthorizedError) { call(Operations::OrgGraph::SetLevelProvider, account, **level_params) }
      assert_raises(OrgGraph::Authorization::Refused) { handler(account).set_fact_provider("cost_centre", "hibob", effective_on: Date.current) }
      assert_raises(OrgGraph::Authorization::Refused) { handler(account).set_level_provider(@region, "hibob", field: FIELD.id, effective_on: Date.current) }
    end

    %w[org_graph_set_fact_provider org_graph_set_level_provider].zip([ fact_params, level_params ]).each do |tool, arguments|
      approval = ask_over_mcp(account, tool, arguments)
      post approve_mcp_approval_path(approval)
      assert_equal "You are not authorized to perform this operation.", flash[:alert], tool
      assert_equal "pending", approval.reload.status, tool
    end
  end

  def assert_routes_taken(account)
    sign_in account.user
    Hris::BaseAdapter.stub(:for, FakeAdapter.new) do
      get tenant_org_graph_settings_fact_field_path("cost_centre")
      assert_response :success
      get tenant_org_graph_settings_level_field_path(@region)
      assert_response :success
      patch tenant_org_graph_settings_fact_provider_path("cost_centre"), params: { provider: "hibob", fields: { cost_centre: FIELD.id } }
      assert_equal "hibob", as_tenant { OrgFactProvider.find_by(fact: "cost_centre").provider }
      patch tenant_org_graph_settings_level_provider_path(@region), params: { provider: "hibob", field: FIELD.id }
      assert_equal FIELD.id, as_tenant { OrgTaxonomyLevel.find(@region).provider_field }
    end

    as_tenant do
      call(Operations::OrgGraph::SetFactProvider, account, fact: "cost_centre", provider: "espalia")
      call(Operations::OrgGraph::SetLevelProvider, account, level_id: @region, provider: "espalia")
      handler(account).set_fact_provider("cost_centre", "hibob", effective_on: Date.current)
      handler(account).set_level_provider(@region, "hibob", field: FIELD.id, effective_on: Date.current)
    end

    %w[org_graph_set_fact_provider org_graph_set_level_provider].zip([ { fact: "cost_centre", provider: "espalia" },
                                                                       { level_id: @region, provider: "espalia" } ]).each do |tool, arguments|
      approval = ask_over_mcp(account, tool, arguments)
      post approve_mcp_approval_path(approval)
      assert_equal "approved", approval.reload.status, tool
    end
  end

  def assert_unchanged
    as_tenant do
      assert_nil OrgFactProvider.find_by(fact: "cost_centre")
      assert_equal [ "espalia", nil ], OrgTaxonomyLevel.find(@region).then { [ it.provider, it.provider_field ] }
    end
  end

  def fact_params = { fact: "cost_centre", provider: "hibob", fields: { "cost_centre" => FIELD.id } }
  def level_params = { level_id: @region, provider: "hibob", field: FIELD.id }

  def ask_over_mcp(account, tool, arguments)
    token = Mcp::AccessToken.create!(application: @application, resource_owner_id: account.user_id, tenant_id: @tenant.id,
                                     scopes: "read write", expires_in: 3600)
    post mcp_server_path,
         params: { jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: tool, arguments: } }.to_json,
         headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
    Mcp::PendingApproval.find(JSON.parse(response.body).dig("result", "meta", "approvalId"))
  end

  def call(operation, account, **params)
    operation.call(context: context(account), params:)
  end

  def handler(account) = OrgGraph::StructureCommandHandler.new(actor: context(account))

  def context(account) = AuthorizationContext.new(user: account.user, tenant_user: account, person: account.person)

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
