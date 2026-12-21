# frozen_string_literal: true

require "test_helper"

class Tenant::OrgRetiredUnitsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .retire_unit(@org[:payments], effective_on: "2026-02-01")
    end
  end

  context "as a tenant admin" do
    setup do
      @admin = user_for(role: :admin)
      sign_in @admin
    end

    should "show a retired unit's activity" do
      get tenant_org_retired_unit_path(@org[:payments])

      assert_response :success
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Payments/
    end

    should "head it with the day it retired, beside its parent open in the tree" do
      get tenant_org_retired_unit_path(@org[:payments])

      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID} time[datetime='2026-02-01']", text: /1 Feb/
      assert_equal "Checkout", Nokogiri::HTML5(response.body).at_css("#org-graph-unit").text
    end

    should "list a unit's retired sub-units, linking to each one's activity" do
      get tenant_org_graph_path(unit: @org[:checkout])

      assert_select "#retired-sub-units ~ ul a[href='#{tenant_org_retired_unit_path(@org[:payments])}']", text: "Payments"
    end

    should "list the retired top-level units under the tree, linking to each one's activity and keeping the window" do
      legacy = retire_top_level_unit

      get tenant_org_graph_path(from: "2026-01-15")

      assert_select "section[aria-labelledby='#{Views::Tenant::OrgGraph::RetiredRoots::ID}']" do
        assert_select "a[href='#{tenant_org_retired_unit_path(legacy, sidebar: 'open', from: '2026-01-15', by: 'effective')}']", text: /Legacy Ops\s*Retired 1 Feb/
        assert_select "a", count: 1
      end
    end

    should "mark the open retired top-level unit as the current page" do
      legacy = retire_top_level_unit

      get tenant_org_retired_unit_path(legacy)

      assert_select "##{Views::Tenant::OrgGraph::RetiredRoots::ID} ~ ul a[aria-current='page']", text: /Legacy Ops/
      assert_select "p", text: "No unit is open, as this retired unit sat at the top of the tree."
    end

    should "keep the retired top-level units under the tree while a drawer is open" do
      retire_top_level_unit

      [ edit_tenant_org_unit_path(@org[:checkout]), new_tenant_org_unit_retirement_path(@org[:checkout]), tenant_org_person_path(@org[:ezra]) ].each do |path|
        get path

        assert_select "##{Views::Tenant::OrgGraph::RetiredRoots::ID} ~ ul a", { text: /Legacy Ops/ }, path
      end
    end

    should "list the retired top-level units once every unit has retired" do
      legacy = retire_top_level_unit
      ActsAsTenant.with_tenant(@tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        %i[checkout platform].each { structure.retire_unit(@org[it], effective_on: "2026-03-01") }
        structure.retire_unit(@org[:engineering], provider: "hibob", effective_on: "2026-03-01")
      end

      get tenant_org_graph_path

      assert_includes response.body, "No units yet"
      assert_select "##{Views::Tenant::OrgGraph::RetiredRoots::ID} ~ ul a", text: /Legacy Ops/
      assert_select "##{Views::Tenant::OrgGraph::RetiredRoots::ID} ~ ul a", text: /Engineering/
    end

    should "link a unit retired in the window to its activity, keeping the window" do
      get tenant_org_graph_path(from: "2026-01-15", to: "2026-02-15")

      assert_select "#org-graph-comparison a[href='#{tenant_org_retired_unit_path(@org[:payments], from: '2026-01-15', to: '2026-02-15', by: 'effective')}']",
                    text: "Payments"
    end

    should "name the same last day in the comparison bar as beside its parent" do
      get tenant_org_graph_path(unit: @org[:checkout], from: "2026-01-15", to: "2026-02-15")

      assert_select "#org-graph-comparison li", text: /Payments\s+retired 1 Feb/
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID} li", text: /Payments · retired 1 Feb/
    end

    should "open beside the nearest unit above it still in the tree, when its parent retired too" do
      ledger, cards = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.set_kind_parents(@org[:squad], parent_ids: [ @org[:team], @org[:squad] ], top: false, effective_on: "2026-01-01")
        structure.create_unit(ledger, "Ledger", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-01-01")
        structure.create_unit(cards, "Cards", level_id: @org[:squad], parent_id: ledger, effective_on: "2026-01-01")
        structure.retire_unit(cards, effective_on: "2026-02-01")
        structure.retire_unit(ledger, effective_on: "2026-03-01")
      end

      get tenant_org_retired_unit_path(cards)

      assert_select "#org-graph-unit", text: /Platform/
    end

    should "open no unit beside one with nothing above it still in the tree" do
      ActsAsTenant.with_tenant(@tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.create_unit(SecureRandom.uuid_v7, "Sales", level_id: @org[:department], provider: "hibob", external_ref: "dept-200", effective_on: "2026-01-01")
        %i[checkout platform].each { structure.retire_unit(@org[it], effective_on: "2026-03-01") }
        structure.retire_unit(@org[:engineering], provider: "hibob", effective_on: "2026-03-01")
      end

      get tenant_org_retired_unit_path(@org[:payments])

      assert_select "#org-graph-unit", count: 0
      assert_select "p", text: "No unit is open, as nothing above this retired unit is still in the tree."
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Payments/
    end

    should "keep the retired unit's activity open when the window changes or clears" do
      get tenant_org_retired_unit_path(@org[:payments], from: "2026-01-15")

      path = tenant_org_retired_unit_path(@org[:payments])
      assert_select "#org-graph-comparison form[action='#{path}']" do
        assert_select "input[name='unit']", count: 0
      end
      assert_select "#org-graph-comparison a[href='#{path}']", text: "Clear"
    end

    should "open the activity panel though the viewer closed it on the Units view" do
      cookies[Views::Tenant::OrgGraph::ShowView.sidebar_cookie(@admin)] = "closed"

      get tenant_org_retired_unit_path(@org[:payments])

      assert_select "button[aria-controls='#{Views::Tenant::OrgGraph::ActivitySidebar::ID}'][aria-expanded='true']"
    end

    should "leave the panel closed once the viewer closes it on a retired unit's activity" do
      cookies[Views::Tenant::OrgGraph::ShowView.retired_sidebar_cookie(@admin)] = "closed"

      get tenant_org_retired_unit_path(@org[:payments])

      assert_select "button[aria-controls='#{Views::Tenant::OrgGraph::ActivitySidebar::ID}'][aria-expanded='false']"
    end

    should "change the retirement back, returning the unit to the tree and opening it there" do
      post change_back_tenant_org_graph_path, params: { cause_id: retirement_cause, unit: @org[:payments] }

      assert_redirected_to tenant_org_graph_path(unit: @org[:payments])
      assert_not ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@org[:payments]).retired? }
    end

    should "come back to the retired unit's activity when a change back is refused" do
      post change_back_tenant_org_graph_path, params: { cause_id: SecureRandom.uuid_v7, unit: @org[:payments] }

      assert_redirected_to tenant_org_retired_unit_path(@org[:payments])
      assert flash[:alert].present?
    end

    should "answer a live unit, an unknown id and a malformed one as not found" do
      [ @org[:checkout], SecureRandom.uuid_v7, "not-a-unit" ].each do |id|
        sign_in @admin # a refused request saves no session
        get tenant_org_retired_unit_path(id)

        assert_response :not_found
      end
    end

    should "show a forgotten person as a former member" do
      get tenant_org_retired_unit_path(@org[:payments])
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Dot Fennick/

      ActsAsTenant.with_tenant(@tenant) do
        @org[:dot].update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
      end

      get tenant_org_retired_unit_path(@org[:payments])

      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /#{Person::FORMER_MEMBER}/
      assert_not_includes response.body, "Dot Fennick"
    end
  end

  context "as the manager of an Org Graph editor" do
    should "show it, as the editor sees it" do
      lead = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
      ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, manager: lead) }
      user_for(person: ActsAsTenant.with_tenant(@tenant) { lead.reload.line_below.first }, org_graph_editor: true)
      sign_in user_for(person: lead)

      get tenant_org_retired_unit_path(@org[:payments])

      assert_response :success
    end
  end

  context "as a member with no right" do
    should "refuse a retired unit and an unknown id alike" do
      member = user_for

      responses = [ @org[:payments], SecureRandom.uuid_v7 ].map do |id|
        sign_in member
        get tenant_org_retired_unit_path(id)
        [ response.status, response.location, flash[:alert] ]
      end

      assert_equal 302, responses.first.first
      assert_equal responses.first, responses.last
    end
  end

  private

  def retire_top_level_unit
    SecureRandom.uuid_v7.tap do |legacy|
      ActsAsTenant.with_tenant(@tenant) do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.create_unit(legacy, "Legacy Ops", level_id: @org[:department], provider: "hibob", external_ref: "dept-900", effective_on: "2026-01-01")
        structure.retire_unit(legacy, provider: "hibob", effective_on: "2026-02-01")
      end
    end
  end

  def retirement_cause
    ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.find_by!(unit_id: @org[:payments], event_type: "UnitRetired").cause_id }
  end

  def user_for(role: :member, person: nil, org_graph_editor: false)
    create(:user).tap do |user|
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user:, role:, person:, org_graph_editor:) }
    end
  end
end
