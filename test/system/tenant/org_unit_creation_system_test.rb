# frozen_string_literal: true

require "application_system_test_case"

# Creating a unit from the Units view and the unit drawer ([#1015](https://github.com/espaliahq/espalia/issues/1015)).
class Tenant::OrgUnitCreationSystemTest < ApplicationSystemTestCase
  include OrgGraphFixture

  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
    end
    @org = build_org_graph(@tenant)
  end

  def unit_named(name) = ActsAsTenant.with_tenant(@tenant) { OrgUnit.live.find_by(name:) }

  context "at desktop width" do
    setup { resize_page_to(*DESKTOP_SIZE) }

    should "create a unit beneath another from its drawer, then open the new unit" do
      sign_in_as(@admin_user)
      visit edit_tenant_org_unit_path(@org[:platform])
      assert_selector "#org-graph-drawer-title", text: "Platform"

      click_selector_with_js_fallback "#org-graph-drawer a[aria-label='Add a unit beneath Platform']", expect_text: "The new unit sits beneath Platform"
      screenshot("creation_beneath")
      js_fill_in "Name", with: "Ledger"
      select "Squad", from: "Type"
      click_button_with_js_fallback "Create unit", expect_text: "Created Ledger."

      assert_selector "#org-graph-drawer-title", text: "Ledger"
      assert_equal @org[:platform], unit_named("Ledger").parent_id
    end
  end

  context "at phone width" do
    setup { resize_page_to(*MOBILE_SIZE) }

    should "create a unit at the top from the Units view" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path
      assert_selector "#unit-#{@org[:platform]}"

      click_link_with_js_fallback "New unit", expect_text: "The new unit sits at the top"
      assert_no_sideways_overflow
      screenshot("creation_top_phone")
      js_fill_in "Name", with: "Labs"
      select "Team", from: "Type"
      click_button_with_js_fallback "Create unit", expect_text: "Created Labs."

      assert_selector "#org-graph-drawer-title", text: "Labs"
      assert_nil unit_named("Labs").parent_id
    end
  end
end
