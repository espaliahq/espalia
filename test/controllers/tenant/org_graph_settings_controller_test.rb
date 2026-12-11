# frozen_string_literal: true

require "test_helper"

class Tenant::OrgGraphSettingsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @admin_user = create(:user)
    @member_user = create(:user)
    @editor_user = create(:user)

    ActsAsTenant.with_tenant(@tenant) do
      admin = create(:person, tenant: @tenant, name: "Ada Admin")
      create(:tenant_user, tenant: @tenant, user: @admin_user, person: admin, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member,
                           person: create(:person, tenant: @tenant, name: "Mo Member"))
      create(:tenant_user, tenant: @tenant, user: @editor_user, role: :member, org_graph_editor: true,
                           person: create(:person, tenant: @tenant, name: "Eve Editor"))
    end
  end

  context "as a tenant admin" do
    setup { sign_in @admin_user }

    should "list the admins and editors, and offer only members who aren't editors yet" do
      get tenant_org_graph_settings_path

      assert_response :success
      panel = Nokogiri::HTML5(response.body).at_css("#org-graph-editors")
      assert_includes panel.text, "Ada Admin"
      assert_includes panel.text, "Eve Editor"
      assert_equal [ "Mo Member" ], panel.css("select[name='person_id'] option").map(&:text)
    end

    should "list an editor with no person record without a way to remove them here" do
      ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: create(:user, email: "no.person@example.com"), role: :member,
                             person: nil, org_graph_editor: true)
      end

      get tenant_org_graph_settings_path

      assert_response :success
      row = Nokogiri::HTML5(response.body).css("#org-graph-editors li").find { it.text.include?("no.person@example.com") }
      assert_nil row.at_css("button")
    end
  end

  context "as an Org Graph editor" do
    setup { sign_in @editor_user }

    should "see the unit types and freshness in the app's own layout, and none of an admin's panels" do
      get tenant_org_graph_settings_path

      assert_response :success
      assert_select "aside[aria-label='Tenant administration sections']", count: 0
      assert_select "#org-graph-levels"
      assert_select "#org-graph-freshness"
      %w[sources handover editors forgetting].each { assert_select "#org-graph-#{it}", count: 0 }
      assert_select "p", text: "The Org Graph's unit types, and how long a fact stays fresh."
    end
  end

  context "with one panel's predicate flipped" do
    should "show an editor only the panel whose writes they gain" do
      sign_in @editor_user

      PANEL_PREDICATES.each do |panel, predicates|
        with_predicates(predicates, true) { get tenant_org_graph_settings_path }

        assert_equal [ panel ], admin_panels_shown, "granting #{panel}"
      end
    end

    should "hide from an admin only the panel whose writes they lose" do
      sign_in @admin_user

      PANEL_PREDICATES.each do |panel, predicates|
        with_predicates(predicates, false) { get tenant_org_graph_settings_path }

        assert_equal PANEL_PREDICATES.keys - [ panel ], admin_panels_shown, "revoking #{panel}"
      end
    end

    should "show each Forgetting form under its own predicate, and the panel for either" do
      sign_in @editor_user

      with_predicates([ [ TenantPolicy, :update_retention_period? ] ], true) { get tenant_org_graph_settings_path }
      assert_select "#org-graph-forgetting #org-graph-retention"
      assert_select "#org-graph-forgetting-schedule", count: 0

      with_predicates([ [ TenantPolicy, :forget_person? ] ], true) { get tenant_org_graph_settings_path }
      assert_select "#org-graph-forgetting #org-graph-forgetting-schedule"
      assert_select "#org-graph-retention", count: 0

      sign_in @admin_user
      with_predicates(PANEL_PREDICATES["forgetting"], false) { get tenant_org_graph_settings_path }
      assert_select "#org-graph-forgetting", count: 0
    end

    should "point at the handover below a type with units only when the handover shows" do
      tenant = create(:tenant, :with_hibob_config)
      admin_user = create(:user)
      ActsAsTenant.with_tenant(tenant) do
        create(:tenant_user, tenant:, user: admin_user, role: :admin)
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        level_id = SecureRandom.uuid_v7
        structure.define_taxonomy([ { level_id:, name: "Team" } ], effective_on: Date.current)
        structure.create_unit(SecureRandom.uuid_v7, "Payments", level_id:, effective_on: Date.current)
      end
      sign_in admin_user
      hint = "It has units, so it changes hands through the handover below."

      get tenant_org_graph_settings_path
      assert_select "#org-graph-levels p", text: hint

      with_predicates([ [ IntegrationsPolicy, :hand_over_hris_level? ] ], false) { get tenant_org_graph_settings_path }
      assert_select "#org-graph-handover", count: 0
      assert_select "#org-graph-levels p", text: hint, count: 0
    end

    should "not read the editors or the retention settings for an editor" do
      sign_in @editor_user

      Operations::OrgGraph::Editors.stub(:call, ->(**) { flunk "read the editors" }) do
        TenantRetentionSetting.stub(:for, ->(*) { flunk "read the retention settings" }) do
          get tenant_org_graph_settings_path
        end
      end

      assert_response :success
    end
  end

  context "as a unit owner or a manager who isn't an editor" do
    should "be turned away" do
      owner_user = create(:user)
      manager_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        owner = create(:person, tenant: @tenant, name: "Olu Owner")
        create(:tenant_user, tenant: @tenant, user: owner_user, person: owner, role: :member)
        manager = create(:person, tenant: @tenant, name: "Mags Manager")
        create(:tenant_user, tenant: @tenant, user: manager_user, person: manager, role: :member)
        create(:person, tenant: @tenant, manager:)
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        level_id = SecureRandom.uuid_v7
        unit_id = SecureRandom.uuid_v7
        structure.define_taxonomy([ { level_id:, name: "Team" } ], effective_on: Date.current)
        structure.create_unit(unit_id, "Payments", level_id:, effective_on: Date.current)
        structure.add_unit_owner(unit_id, owner.id, effective_on: Date.current)
      end

      [ owner_user, manager_user ].each do |user|
        sign_in user
        get tenant_org_graph_settings_path

        assert_redirected_to root_path
      end
    end
  end

  context "as a member" do
    setup { sign_in @member_user }

    should "be turned away" do
      get tenant_org_graph_settings_path

      assert_redirected_to root_path
    end
  end

  PANEL_PREDICATES = {
    "sources" => [ [ OrgGraphPolicy, :choose_source? ] ],
    "handover" => [ [ IntegrationsPolicy, :hand_over_hris_level? ] ],
    "editors" => [ [ TenantPolicy, :manage_org_graph_editors? ] ],
    "forgetting" => [ [ TenantPolicy, :update_retention_period? ], [ TenantPolicy, :forget_person? ] ]
  }.freeze

  private

  def admin_panels_shown
    page = Nokogiri::HTML5(response.body)
    PANEL_PREDICATES.keys.select { page.at_css("#org-graph-#{it}") }
  end

  def with_predicates(predicates, value)
    originals = predicates.map { |klass, name| [ klass, name, klass.instance_method(name) ] }
    predicates.each { |klass, name| klass.define_method(name) { value } }
    yield
  ensure
    originals.each { |klass, name, original| klass.define_method(name, original) }
  end
end
