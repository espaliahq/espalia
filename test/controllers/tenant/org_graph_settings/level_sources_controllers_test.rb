# frozen_string_literal: true

require "test_helper"

class Tenant::OrgGraphSettings::LevelSourcesControllersTest < ActionDispatch::IntegrationTest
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
    @admin_user = create(:user)
    @member_user = create(:user)
    @squad_id = SecureRandom.uuid_v7
    @tribe_id = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1")
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.define_taxonomy([ { level_id: @tribe_id, name: "Tribe" }, { level_id: @squad_id, name: "Squad" } ],
                                effective_on: Date.current)
      structure.create_unit(SecureRandom.uuid_v7, "Payments", level_id: @squad_id, effective_on: Date.current)
    end
    @adapter = FakeAdapter.new({ "hb-1" => Hris::FieldValue.new(state: :value, id: "7", label: "Payments") })
  end

  def level(id) = ActsAsTenant.with_tenant(@tenant) { OrgTaxonomyLevel.find(id) }

  def hand_tribe_to_hibob
    Hris::BaseAdapter.stub(:for, @adapter) do
      patch tenant_org_graph_settings_level_provider_path(@tribe_id), params: { provider: "hibob", field: TEAM.id }
    end
  end

  def hold_a_unit_in_an_hris_tribe
    ActsAsTenant.with_tenant(@tenant) do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.set_level_provider(@tribe_id, "hibob", field: TEAM.id, effective_on: Date.current)
      structure.create_unit(SecureRandom.uuid_v7, "Platform", level_id: @tribe_id, provider: "hibob", external_ref: "7",
                                                             effective_on: Date.current)
    end
  end

  context "as a tenant admin" do
    setup { sign_in @admin_user }

    should "offer the handover for a type an HRIS supplies that holds units once the HRIS is disconnected" do
      hold_a_unit_in_an_hris_tribe
      @tenant.reload.disconnect_hris!

      get tenant_org_graph_settings_path

      assert_select "#org-graph-handover-#{@tribe_id}"
      assert_select "#org-graph-level-espalia-#{@tribe_id}", count: 0
      assert_select "#org-graph-levels", text: /A tenant admin chooses/, count: 0
    end

    should "read an empty level from an HRIS field, and hold it in Espalia again" do
      hand_tribe_to_hibob

      assert_redirected_to tenant_org_graph_settings_path
      assert_equal "Tribe is now read from the HiBob field you chose.", flash[:notice]
      assert_equal [ "hibob", TEAM.id ], level(@tribe_id).then { [ it.provider, it.provider_field ] }

      patch tenant_org_graph_settings_level_provider_path(@tribe_id), params: { provider: "espalia" }
      assert_equal "Tribe now comes from Espalia.", flash[:notice]
    end

    should "give an admin each type's choice of source in place of the note an editor sees" do
      hand_tribe_to_hibob

      Hris::BaseAdapter.stub(:for, @adapter) { get tenant_org_graph_settings_path }

      assert_response :success
      assert_select "#org-graph-level-espalia-#{@tribe_id}"
      assert_select "#org-graph-level-#{@tribe_id} turbo-frame"
      assert_select "#org-graph-level-#{@squad_id}", text: /changes hands through the handover below/
      assert_select "#org-graph-handover-#{@squad_id}"
      assert_select "#org-graph-levels", text: /A tenant admin chooses/, count: 0
    end

    should "offer to hold a fact or an empty level in Espalia again once the HRIS is disconnected" do
      hand_tribe_to_hibob
      patch tenant_org_graph_settings_fact_provider_path("cost_centre"), params: { provider: "hibob" }
      @tenant.reload.disconnect_hris!

      get tenant_org_graph_settings_path

      assert_select "#org-graph-sources p", text: /nothing updates a fact that still comes from one/
      assert_select "#org-graph-fact-cost_centre select[name=provider] option", text: "Espalia"
      assert_select "#org-graph-fact-title select", count: 0
      assert_select "#org-graph-level-espalia-#{@tribe_id}"
      assert_select "#org-graph-level-#{@tribe_id}", text: /A tenant admin chooses/, count: 0
    end

    should "say why a level that holds units can't change hands here" do
      Hris::BaseAdapter.stub(:for, @adapter) do
        patch tenant_org_graph_settings_level_provider_path(@squad_id), params: { provider: "hibob", field: TEAM.id }
      end

      assert_match(/\ASquad did not change: .*hand it over instead/, flash[:alert])
      assert_equal "espalia", level(@squad_id).provider
    end

    should "say an HRIS level needs a field" do
      patch tenant_org_graph_settings_level_provider_path(@tribe_id), params: { provider: "hibob" }

      assert_equal "Tribe did not change: name the HRIS field this level's units are read from", flash[:alert]
    end

    should "preview the units a field would make, and offer to use it" do
      Hris::BaseAdapter.stub(:for, @adapter) do
        get tenant_org_graph_settings_level_field_path(@tribe_id, field_id: TEAM.id)
      end

      frame = "turbo-frame#org-graph-field-level-#{@tribe_id}"
      assert_select "#{frame} label", text: "HRIS field for Tribe"
      assert_select "#{frame} h3", text: "Team as the unit type"
      assert_select "#{frame} li", text: /Payments\s*1 person/
      assert_select "#{frame} form[data-turbo-frame=_top] input[name=field][value='#{TEAM.id}']"
    end

    should "show each level with its source and units, and a picker only for an empty one" do
      Hris::BaseAdapter.stub(:for, @adapter) { get tenant_org_graph_settings_path }

      assert_select "#org-graph-level-#{@tribe_id}", text: /Managed here · 0 units/
      assert_select "#org-graph-level-#{@tribe_id} turbo-frame#org-graph-field-level-#{@tribe_id}"
      assert_select "#org-graph-level-#{@squad_id}", text: /changes hands through the handover/
      assert_select "#org-graph-level-#{@squad_id} turbo-frame", count: 0
    end

    should "not find a level that isn't in the taxonomy" do
      get tenant_org_graph_settings_level_field_path(SecureRandom.uuid_v7)

      assert_response :not_found
    end
  end

  context "as an Org Graph editor" do
    setup do
      editor = create(:user)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: editor, role: :member, org_graph_editor: true) }
      sign_in editor
    end

    should "not change a level's source" do
      hand_tribe_to_hibob

      assert_redirected_to root_path
      assert_equal "espalia", level(@tribe_id).provider
    end

    should "not list the HRIS's fields" do
      Hris::BaseAdapter.stub(:for, @adapter) { get tenant_org_graph_settings_level_field_path(@tribe_id) }

      assert_redirected_to root_path
    end

    should "see each level on Settings with no field picker and no way to hold it in Espalia" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .set_level_provider(@tribe_id, "hibob", field: TEAM.id, effective_on: Date.current)
      end

      Hris::BaseAdapter.stub(:for, @adapter) { get tenant_org_graph_settings_path }

      assert_response :success
      assert_select "#org-graph-level-#{@tribe_id}", text: /Tribe/
      assert_select "#org-graph-levels turbo-frame", count: 0
      assert_select "#org-graph-level-espalia-#{@tribe_id}", count: 0
      assert_select "#org-graph-level-#{@tribe_id}", text: /A tenant admin chooses where this type is read from\./
      assert_select "#org-graph-level-#{@squad_id}", text: /A tenant admin chooses/
    end

    should "say an admin chooses only for a type an HRIS supplies once the HRIS is disconnected" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .set_level_provider(@tribe_id, "hibob", field: TEAM.id, effective_on: Date.current)
      end
      @tenant.reload.disconnect_hris!

      get tenant_org_graph_settings_path

      assert_select "#org-graph-level-#{@tribe_id}", text: /A tenant admin chooses/
      assert_select "#org-graph-level-#{@squad_id}", text: /A tenant admin chooses/, count: 0
    end

    should "say an admin chooses for a type an HRIS supplies that holds units once the HRIS is disconnected" do
      hold_a_unit_in_an_hris_tribe
      @tenant.reload.disconnect_hris!

      get tenant_org_graph_settings_path

      assert_select "#org-graph-level-#{@tribe_id}", text: /holds Platform/
      assert_select "#org-graph-level-#{@tribe_id}", text: /A tenant admin chooses where this type is read from\./
    end
  end

  context "as a member" do
    setup { sign_in @member_user }

    should "not change a level's source" do
      hand_tribe_to_hibob

      assert_redirected_to root_path
      assert_equal "espalia", level(@tribe_id).provider
    end
  end
end
