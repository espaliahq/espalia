# frozen_string_literal: true

require "test_helper"

# Who may open Org Graph settings on the web is who may read its sources
# through the MCP server, and an editor who opens it still can't preview an
# HRIS field or hand a type over, on either path
# ([#781](https://github.com/espaliahq/espalia/issues/781)).
class Operations::OrgGraph::SettingsAccessParityTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  TEAM = Hris::Field.new(id: "work.customColumns.column_team", name: "Team", kind: :list, category: "work", field_type: "list")

  FakeAdapter = Struct.new(:values) do
    include Hris::FieldRows

    def provider_name = "hibob"
    include Hris::SelectableField

    def catalogue_id(field_id) = field_id
    def field_catalogue = [ TEAM ]
    def read_field(_field_id, kind:, alongside: nil) = values
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @level_id = SecureRandom.uuid_v7
    @accounts = as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.define_taxonomy([ { level_id: @level_id, name: "Team" } ], effective_on: Date.current)
      unit_id = SecureRandom.uuid_v7
      structure.create_unit(unit_id, "Payments", level_id: @level_id, effective_on: Date.current)

      accounts = {
        admin: account(role: :admin),
        editor: account,
        owner: account,
        manager: account,
        member: account
      }
      AccountGrants::CommandHandler.new.add(:org_graph_editor, accounts[:editor])
      accounts[:editor].reload
      structure.add_unit_owner(unit_id, accounts[:owner].person_id, effective_on: Date.current)
      create(:person, tenant: @tenant, manager: accounts[:manager].person, hris_source: "hibob", external_id: "hb-1")
      accounts
    end
    @adapter = FakeAdapter.new({ "hb-1" => Hris::FieldValue.new(state: :value, id: "7", label: "Payments") })
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def account(role: :member)
    create(:tenant_user, tenant: @tenant, user: create(:user), role:, person: create(:person, tenant: @tenant))
  end

  def operation_allows?(account, operation, **params)
    Hris::BaseAdapter.stub(:for, @adapter) do
      as_tenant do
        operation.call(context: AuthorizationContext.new(user: account.user, tenant_user: account, person: account.person),
                       params:)
      end
    end
    true
  rescue Pundit::NotAuthorizedError
    false
  end

  def web_allows?(account, path)
    sign_in account.user
    Hris::BaseAdapter.stub(:for, @adapter) { get path }
    response.successful?
  end

  should "let the same people open Settings on the web as read the sources through the MCP server" do
    @accounts.each do |name, account|
      web = web_allows?(account, tenant_org_graph_settings_path)
      operation = operation_allows?(account, Operations::OrgGraph::Sources)

      assert_equal operation, web, "#{name}: web #{web}, operation #{operation}"
      assert_equal %i[admin editor].include?(name), web, name
    end
  end

  should "refuse an editor an HRIS field preview, on the web and through the operation" do
    editor = @accounts[:editor]

    assert_not web_allows?(editor, tenant_org_graph_settings_level_field_path(@level_id, field_id: TEAM.id))
    assert_not web_allows?(editor, tenant_org_graph_settings_fact_field_path("cost_centre", field_id: TEAM.id))
    assert_not operation_allows?(editor, Operations::Integrations::HrisFieldPreview, field_id: TEAM.id, target: "level")
  end

  should "refuse an editor the integrations page and the handover tools" do
    editor = @accounts[:editor]

    assert_not web_allows?(editor, tenant_integration_path("hris"))
    assert_not web_allows?(editor, tenant_org_graph_settings_level_handover_path(@level_id))
    assert_not operation_allows?(editor, Operations::Integrations::HrisLevelHandover, level_id: @level_id)
    assert_not operation_allows?(editor, Operations::Integrations::HandOverHrisLevel,
                                 level_id: @level_id, field_id: TEAM.id, matches: {}, fingerprint: "x")
    assert_not operation_allows?(editor, Operations::Integrations::HandBackHrisLevel, level_id: @level_id, fingerprint: "x")
  end
end
