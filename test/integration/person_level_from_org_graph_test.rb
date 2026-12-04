# frozen_string_literal: true

require "test_helper"
require_relative "../support/rebuild_lock"

# A workspace that set Espalia as the provider of people's levels, while its
# HRIS still sends another level: every surface that shows or resolves a
# person's level reads the Org Graph's, as the feed assigns by it.
class PersonLevelFromOrgGraphTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include RebuildLock

  HIBOB = { provider: "hibob", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config, person_development_fed_at: Time.current)
    @tenant.claim_hris_facts!
    @admin = create(:user, password: "password123")
    people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

    as_tenant do
      @admin_tenant_user = create(:tenant_user, tenant: @tenant, user: @admin, role: :admin)
      @framework = create(:framework_state)
      @e_role = create(:framework_role, code: "E", name: "Software Engineer")
      [ 5, 6 ].each { create(:framework_level, role_id: @e_role.role_id, ordinal: it, code: "E#{it}", title: "E#{it}") }
      @ada = create(:person, tenant: @tenant, name: "Ada Quill", job_title: "Software Engineer", hris_source: "hibob",
                             external_id: "hb-ada", status: "active", hris_level_ordinal: 5)
      @kit = create(:person, tenant: @tenant, name: "Kit Lark", job_title: "Data Wrangler", hris_source: "hibob",
                             external_id: "hb-kit", status: "active", hris_level_ordinal: 2)
      people.record_person(@ada.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5")
      people.record_person(@kit.id, **HIBOB, employment_status: "employed", title: "Data Wrangler", level: "2")

      structure.set_fact_provider("level", "espalia", effective_on: Date.current)
      people.change_level(@ada.id, "6", provider: "espalia", effective_on: Date.current)
      people.change_level(@kit.id, "4", provider: "espalia", effective_on: Date.current)

      @team = SecureRandom.uuid_v7
      team_type = SecureRandom.uuid_v7
      structure.define_taxonomy([ { level_id: team_type, name: "Team" } ], effective_on: "2026-01-01")
      structure.create_unit(@team, "Platform", level_id: team_type, effective_on: "2026-01-01")
      people.set_membership(@ada.id, @team, provider: "espalia", effective_on: "2026-02-01")

      OrgGraph::PersonDevelopmentFeed.new(@tenant).reconcile(@ada.id)
    end
    sign_in @admin
  end

  should "assign by the level fact, and resolve the same assignment the feed made" do
    held = as_tenant { PersonDevelopment::CommandHandler.new.load(@ada.id, @framework.framework_id) }
    row = as_tenant { Integrations::HrisTitleResolution.new(@tenant).rows([ @ada ]).sole }

    assert_equal [ "E L6", "E L6", 6 ], [ row.assigned_label, row.target_label, row.level_ordinal ]
    assert_equal held.level_id, row.level.level_id
    assert_equal :assigned, row.status
  end

  should "show the fact's level on the HRIS page, its titles table and its mapping modal" do
    get tenant_integration_path("hris")

    assert_response :success
    assert_select "tr[data-unmapped-title='Data Wrangler'] td", text: "L4"
    assert_select "td span", text: "Assigned"
    assert_select "td", text: "Platform"
    assert_select "#hris-mapping-level-hint", text: /comes from the Org Graph, supplied by the HRIS unless the workspace set another provider/
  end

  should "give the fact's level in all three title tools" do
    titles = run_tool(Operations::Integrations::HrisTitles)
    assert_equal [ 4 ], titles[:titles].find { it[:title] == "Data Wrangler" }[:hris_levels]

    mapped = run_tool(Operations::Integrations::MapHrisTitle, title: "Data Wrangler", framework_role_code: "E")
    assert_equal [ 4 ], mapped[:people].pluck(:hris_level)

    unmapped = run_tool(Operations::Integrations::UnmapHrisTitle, title: "Software Engineer")
    assert_equal [ 6 ], unmapped[:people].pluck(:hris_level)
  end

  should "badge the fact's level on the Org Graph page" do
    get tenant_org_graph_path(unit: @team)

    assert_select "#unit-#{@team}", text: /L6/
    assert_select "#unit-#{@team}", text: /L5/, count: 0
  end

  context "while the history projection is being rebuilt" do
    should "show no level on the HRIS page, and say why" do
      while_rebuilding(@tenant, OrgGraph::Projections::History, OrgGraph::Projections::Members) do
        get tenant_integration_path("hris")

        assert_response :success
        assert_select "[data-people-rebuilding]", text: /the Org Graph is being rebuilt/
        assert_select "#unmapped-titles [data-titles-rebuilding]", text: /Unmapped titles aren't shown/
        assert_select "tr[data-unmapped-title]", count: 0
        assert_select "td", text: /\AL\d+\z/, count: 0
      end
    end

    should "refuse the three title tools, as other Org Graph reads do, and save no mapping" do
      mappings = @tenant.reload.hris_config.as_json
      while_rebuilding(@tenant, OrgGraph::Projections::History) do
        [
          [ Operations::Integrations::HrisTitles, {} ],
          [ Operations::Integrations::MapHrisTitle, { title: "Data Wrangler", framework_role_code: "E" } ],
          [ Operations::Integrations::UnmapHrisTitle, { title: "Software Engineer" } ]
        ].each do |operation, params|
          error = assert_raises(Operations::Base::ParameterError) { run_tool(operation, **params) }
          assert_equal "The Org Graph is being rebuilt; try again in a minute.", error.message
        end
      end
      assert_equal mappings, @tenant.reload.hris_config.as_json
    end

    should "badge no level on the Org Graph page, and say why" do
      while_rebuilding(@tenant, OrgGraph::Projections::History) do
        get tenant_org_graph_path(unit: @team)

        assert_response :success
        assert_select "[data-levels-rebuilding]", text: /Levels aren't shown/
        assert_select "#unit-#{@team}", text: /L[56]/, count: 0
      end
    end

    should "say nothing about levels to a manager, who never sees them" do
      member = create(:user, password: "password123")
      as_tenant do
        create(:tenant_user, tenant: @tenant, user: member, role: :member, person: @kit)
        @ada.update!(manager_id: @kit.id)
      end
      sign_in member

      while_rebuilding(@tenant, OrgGraph::Projections::History) do
        get tenant_org_graph_path(unit: @team)

        assert_response :success
        assert_select "[data-levels-rebuilding]", count: 0
      end
    end
  end

  private

  def run_tool(operation, **params)
    context = AuthorizationContext.new(user: @admin, tenant_user: @admin_tenant_user, person: nil)
    as_tenant { operation.call(context:, params:) }
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
