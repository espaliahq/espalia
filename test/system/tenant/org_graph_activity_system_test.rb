# frozen_string_literal: true

require "application_system_test_case"

class Tenant::OrgGraphActivitySystemTest < ApplicationSystemTestCase
  include OrgGraphFixture

  SIDEBAR = "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}".freeze
  TOGGLE = "button[aria-controls='#{Views::Tenant::OrgGraph::ActivitySidebar::ID}']".freeze

  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
    end
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: "reorg-1").tap do |handler|
        handler.move_membership(@org[:cyril].id, @org[:checkout], @org[:platform], effective_on: "2026-02-01")
        handler.move_membership(@org[:dot].id, @org[:payments], @org[:platform], effective_on: "2026-02-01")
      end
    end
  end

  def change_back_button(field, value) = "#{SIDEBAR} form:has(input[name='#{field}'][value='#{value}']) button"

  def brook_added
    ActsAsTenant.with_tenant(@tenant) do
      OrgUnitActivity.for_unit(@org[:platform]).find_by!(person_id: @org[:brook].id, event_type: "MembershipSet")
    end
  end

  context "at desktop width" do
    setup { page.driver.browser.manage.window.resize_to(*DESKTOP_SIZE) }

    should "show the opened unit's activity beside it, open a group's parts and change one back" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])

      sidebar = find(SIDEBAR)
      assert_operator find("#org-graph-unit").rect.x, :<, sidebar.rect.x, "the sidebar sits beside the unit"
      within(SIDEBAR) do
        assert_text "Moved 2 people in"
        assert_text "This changes it back in all 3 units it touched."
        assert_text "Can't change back: Unit Created can't be changed back"
        find("summary", text: "Show 2 parts").click
        assert_text "Moved Cyril Moss in from Checkout"
      end
      screenshot("activity_sidebar")

      click_selector_with_js_fallback(change_back_button("entry_id", brook_added.id), expect_text: "Changed back.")

      within(SIDEBAR) do
        assert_text "Removed Brook Tamsin"
        assert_selector "li", text: /Added Brook Tamsin.*Changed back/m
      end
      within("#unit-#{@org[:platform]}") { assert_no_text "Brook Tamsin" }
    end

    should "change a whole group back, in every unit it touched" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])

      click_selector_with_js_fallback(change_back_button("cause_id", "reorg-1"), expect_text: "Changed back.")

      within(SIDEBAR) { assert_text "Moved 2 people out" }
      within("#unit-#{@org[:platform]}") { assert_no_text "Cyril Moss" }
      visit tenant_org_graph_path(unit: @org[:payments])
      within("#unit-#{@org[:payments]}") { assert_text "Dot Fennick" }
    end

    should "close the panel to give the unit the width, and keep it closed on the next visit" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      open_width = find("section[aria-labelledby='org-graph-unit']").rect.width

      toggle_panel
      assert_no_selector SIDEBAR, visible: true
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_includes current_url, "sidebar=closed"
      assert_operator find("section[aria-labelledby='org-graph-unit']").rect.width, :>, open_width

      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector "#org-graph-unit", text: "Platform"
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_no_selector SIDEBAR, visible: true
    end
  end

  context "at phone width" do
    setup { page.driver.browser.manage.window.resize_to(*MOBILE_SIZE) }

    should "start closed, open over the unit, close on Back, and change an entry back from it" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector "#org-graph-unit", text: "Platform"
      wait_for_stimulus "activity-pane"
      assert_no_selector SIDEBAR, visible: true
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_no_sideways_overflow
      assert_no_stolen_taps

      toggle_panel
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      screenshot("activity_sidebar_phone")
      assert_no_sideways_overflow

      page.go_back
      assert_no_selector SIDEBAR, visible: true
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_selector "#org-graph-unit", text: "Platform"

      toggle_panel
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      click_selector_with_js_fallback(change_back_button("entry_id", brook_added.id), expect_text: "Changed back.")
      within(SIDEBAR) { assert_text "Removed Brook Tamsin" }
    end

    should "close the panel once a unit is chosen from the page" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform], sidebar: "open")
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"

      page.execute_script(<<~JS, "a[href*='unit=#{@org[:payments]}']")
        document.querySelector(arguments[0]).dispatchEvent(
          new MouseEvent("click", { bubbles: true, cancelable: true, view: window })
        )
      JS
      assert_selector "#org-graph-unit", text: "Payments"
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_no_selector SIDEBAR, visible: true
    end
  end

  private

  def toggle_panel
    wait_for_stimulus "activity-pane"
    page.execute_script("document.querySelector(arguments[0]).click()", TOGGLE)
  end
end
