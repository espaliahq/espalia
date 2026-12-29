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

  LINE = "Brook Tamsin's reporting line changed, so who may change this structure changed"

  def change_brooks_line
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .add_unit_owner(@org[:checkout], @org[:brook].id, effective_on: "2026-01-05")
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.apply_facts(@org[:brook].id, provider: "espalia", effective_on: "2026-01-05", manager_id: @org[:ezra].id)
      handler.apply_facts(@org[:brook].id, provider: "espalia", effective_on: "2026-03-01", manager_id: @org[:ada].id)
    end
  end

  def sign_in_brook
    user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) { FactoryBot.create(:tenant_user, tenant: @tenant, user:, person: @org[:brook]) }
    sign_in_as(user)
  end

  def restore_cyrils_move(change_back_on: nil, restore_on: nil)
    ActsAsTenant.with_tenant(@tenant) do
      move = OrgUnitActivity.caused_by("reorg-1").find_by!(unit_id: @org[:platform], person_id: @org[:cyril].id)
      handler = OrgGraph::ChangeBackHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.change_back(move, effective_on: change_back_on)
      handler.change_back(OrgUnitActivity.find_by!(changes_back_id: move.event_id), effective_on: restore_on)
    end
  end

  RESTORED = "This was restored after its change back; change that restoration back instead"

  def assert_restored_part_points_to_its_restoration
    within(SIDEBAR) do
      find("summary", text: "Show 2 parts").click
      assert_selector "li", text: /Moved Cyril Moss in from Checkout.*#{Regexp.escape(RESTORED)}/m
    end
  end

  def change_restored_group_back
    click_selector_with_js_fallback(change_back_button("cause_id", "reorg-1"), expect_text: "Changed back.")
    within(SIDEBAR) { assert_text "Moved 2 people out" }
    within("#unit-#{@org[:platform]}") { assert_no_text "Cyril Moss" }
    { checkout: "Cyril Moss", payments: "Dot Fennick" }.each do |unit, person|
      visit tenant_org_graph_path(unit: @org[unit])
      within("#unit-#{@org[unit]}") { assert_text person }
    end
  end

  def brook_added
    ActsAsTenant.with_tenant(@tenant) do
      OrgUnitActivity.for_unit(@org[:platform]).find_by!(person_id: @org[:brook].id, event_type: "MembershipSet")
    end
  end

  def work_in_tokyo
    @tenant.update!(time_zone: "Asia/Tokyo")
    learned = ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).rename_unit(@org[:platform], "Platform in Tokyo", effective_on: Date.current)
      OrgUnitActivity.for_unit(@org[:platform]).maximum(:learned_at)
    end.in_time_zone("Asia/Tokyo")
    "learned #{learned.strftime('%-d %b')} at #{learned.strftime('%H:%M')}"
  end

  context "at desktop width" do
    setup { resize_page_to(*DESKTOP_SIZE) }

    should "say when a change was learned in the tenant's own day and time (#939)" do
      learned = work_in_tokyo
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])

      within(SIDEBAR) { assert_text learned }
    end

    should "show the opened unit's activity beside it, open a group's parts and change one back" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])

      sidebar = find(SIDEBAR)
      assert_operator find("#org-graph-unit").rect.x, :<, sidebar.rect.x, "the sidebar sits beside the unit"
      within(SIDEBAR) do
        assert_text "Moved 2 people in"
        assert_text "This changes it back in all 3 units it touched."
        assert_text "Can't change back: Platform has changed since it was created, so its creation can't be changed back"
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

    should "change a whole group back once a part changed back alone was restored" do
      restore_cyrils_move
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])

      assert_restored_part_points_to_its_restoration
      change_restored_group_back
    end

    should "refuse to change a group back once a restored part went out of force again" do
      restore_cyrils_move(change_back_on: "2026-03-01", restore_on: "2026-04-01")
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])

      within(SIDEBAR) { assert_text(/Can't change back: A change to .+ was changed back and restored on other days/) }
      assert_no_selector change_back_button("cause_id", "reorg-1")
      within("#unit-#{@org[:platform]}") { assert_text "Cyril Moss" }
    end

    should "show a unit brought back with its members, and say so in its activity" do
      retire_payments
      change_payments_back
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:payments])

      within("#unit-#{@org[:payments]}") { assert_text "Ada Quill" }
      within(SIDEBAR) { assert_text "brought the unit back" }
      screenshot("unit_brought_back")
    end

    should "change back a unit's creation, and say so in the retired unit's activity (#892)" do
      basket = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: "plan-1")
                                         .create_unit(basket, "Basket", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-03-01")
      end
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: basket)

      created = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.find_by!(unit_id: basket, event_type: "UnitCreated") }
      click_selector_with_js_fallback(change_back_button("entry_id", created.id), expect_text: "Changed back.")

      visit tenant_org_retired_unit_path(basket)
      within(SIDEBAR) do
        assert_text "Changed back the unit's creation"
        assert_selector "li", text: /Created the unit.*Changed back/m
      end
      screenshot("creation_changed_back")
    end

    should "open a retired sub-unit's activity beside its parent and change its retirement back (#790)" do
      retire_payments
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:checkout])

      within(SIDEBAR) { click_link "Payments" }

      assert_selector "#org-graph-unit", text: "Checkout"
      sidebar = find(SIDEBAR)
      assert_operator find("#org-graph-unit").rect.x, :<, sidebar.rect.x, "the retired unit's activity sits beside its parent"
      within(SIDEBAR) do
        assert_text "Payments"
        assert_text "Retired 1 Mar"
        assert_text "retired the unit"
      end
      screenshot("retired_unit_activity")

      click_selector_with_js_fallback(change_back_button("cause_id", "retire-payments"), expect_text: "Changed back.")

      assert_selector "#org-graph-unit", text: "Payments"
      within("#unit-#{@org[:payments]}") { assert_text "Ada Quill" }
    end

    should "say how many last days a retirement's change back will leave, then that it left them" do
      ada_kept_back
      sign_in_as(@admin_user)
      visit tenant_org_retired_unit_path(@org[:payments])

      within(SIDEBAR) { assert_text "1 last day will stay where it is." }
      screenshot("ends_kept_preview")

      click_selector_with_js_fallback(change_back_button("cause_id", "retire-payments"), expect_text: "Changed back.")
      within(SIDEBAR) { assert_text "Brought the unit back, leaving 1 last day where it was" }
    end

    should "change a retirement back with a held type under a new id, the choice that is picked first (#1132)" do
      retire_payments_after_lane_was_held
      sign_in_as(@admin_user)
      visit tenant_org_retired_unit_path(@org[:payments])

      within(SIDEBAR) do
        assert_text "Lane was a type of Platform's structure after Payments's structure was withdrawn."
        assert_checked_field "Bring Lane back under a new id"
        assert_unchecked_field "Leave Lane out"
      end
      screenshot("held_type_choice")

      click_selector_with_js_fallback(change_back_button("cause_id", "retire-payments"), expect_text: "Changed back.")

      assert_selector "#org-graph-unit", text: "Payments"
      assert_equal [ "Lane", "Bay" ], payments_type_names
    end

    should "offer only a new id for a held type a unit returning in the same change is of (#1132)" do
      retire_payments_after_lane_was_held(with_a_lane: true)
      sign_in_as(@admin_user)
      visit tenant_org_retired_unit_path(@org[:payments])

      within(SIDEBAR) do
        assert_checked_field "Bring Lane back under a new id"
        assert_no_field "Leave Lane out"
      end

      click_selector_with_js_fallback(change_back_button("cause_id", "retire-payments"), expect_text: "Changed back.")

      assert_equal [ "Lane", "Bay" ], payments_type_names
    end

    should "open a retired top-level unit's activity from under the tree (#874)" do
      retire_legacy_ops
      sign_in_as(@admin_user)
      visit tenant_org_graph_path

      within("section[aria-labelledby='#{Views::Tenant::OrgGraph::RetiredRoots::ID}']") { click_link "Legacy Ops" }

      within(SIDEBAR) { assert_text "Retired 1 Feb" }
      assert_selector "a[aria-current='page']", text: "Legacy Ops"
      screenshot("retired_top_level_unit")
      assert_no_sideways_overflow
    end

    should "open a retired unit's activity from a comparison, though the viewer had closed the panel" do
      retire_payments
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:checkout], from: "2026-02-15", to: "2026-03-15")
      toggle_activity_panel
      assert_no_selector SIDEBAR, visible: true

      within("#org-graph-comparison") { click_link "Payments" }

      assert_selector SIDEBAR, visible: true, text: "Retired 1 Mar"
    end

    should "show a reporting-line change in full to an admin, and only that it happened to the owner" do
      change_brooks_line
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:payments])

      within(SIDEBAR) do
        assert_selector "li", text: /#{LINE}.*Espalia · took effect.*Can't change back: This follows a reporting line/m
      end
      screenshot("reporting_line_full")

      Capybara.reset_session!
      sign_in_brook
      visit tenant_org_graph_path(unit: @org[:payments])

      within(SIDEBAR) do
        line = find("li", text: "Who may change this structure changed")
        assert_no_match(/reporting line|Brook|Espalia/, line.text)
      end
      screenshot("reporting_line_short")
    end

    should "say when reporting-line changes couldn't be loaded, and still list the unit's own changes" do
      change_brooks_line
      sign_in_as(@admin_user)

      with_slow_reporting_lines { visit tenant_org_graph_path(unit: @org[:payments]) }

      within(SIDEBAR) do
        assert_text Views::Tenant::OrgGraph::ActivitySidebar::LINES_UNAVAILABLE
        assert_text "Created the unit"
        assert_no_text LINE
      end
      screenshot("reporting_lines_unavailable")
    end

    should "show no later page when reporting-line changes couldn't be loaded, and lead back to the first" do
      change_brooks_line
      sign_in_as(@admin_user)

      with_slow_reporting_lines { visit tenant_org_graph_path(unit: @org[:payments], activity_page: 2) }

      within(SIDEBAR) do
        assert_text Views::Tenant::OrgGraph::ActivitySidebar::PAGE_UNAVAILABLE
        assert_no_selector "li"
        assert_no_link "Newer"
      end
      screenshot("later_page_unavailable")

      click_with_retry(expect_text: LINE) { within(SIDEBAR) { click_link "Go back to the first page" } }

      within(SIDEBAR) { assert_text LINE }
      assert_no_text Views::Tenant::OrgGraph::ActivitySidebar::PAGE_UNAVAILABLE
    end

    should "close the panel to give the unit the width, and keep it closed on the next visit" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      open_width = find("section[aria-labelledby='org-graph-unit']").rect.width

      toggle_activity_panel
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
    setup { resize_page_to(*MOBILE_SIZE) }

    should "say when a change was learned in the tenant's own day and time, with no sideways scroll (#939)" do
      learned = work_in_tokyo
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector "#org-graph-unit", text: "Platform"
      toggle_activity_panel

      assert_selector SIDEBAR, visible: true, text: learned
      assert_no_sideways_overflow
    end

    should "show a reporting-line change in the panel with no sideways scroll" do
      change_brooks_line
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:payments])
      assert_selector "#org-graph-unit", text: "Payments"
      toggle_activity_panel

      assert_selector SIDEBAR, visible: true, text: LINE
      screenshot("reporting_line_phone")
      assert_no_sideways_overflow
    end

    should "change a retirement back leaving a held type out, with no sideways scroll (#1132)" do
      retire_payments_after_lane_was_held
      sign_in_as(@admin_user)
      visit tenant_org_retired_unit_path(@org[:payments])
      toggle_activity_panel

      within(SIDEBAR) { choose "Leave Lane out" }
      screenshot("held_type_choice_phone")
      assert_no_sideways_overflow

      click_selector_with_js_fallback(change_back_button("cause_id", "retire-payments"), expect_text: "Changed back.")

      assert_selector "#org-graph-unit", text: "Payments"
      assert_equal [ "Bay" ], payments_type_names
    end

    should "open a retired top-level unit's activity from under the tree, with no sideways scroll (#874)" do
      retire_legacy_ops
      sign_in_as(@admin_user)
      visit tenant_org_graph_path

      within("section[aria-labelledby='#{Views::Tenant::OrgGraph::RetiredRoots::ID}']") { click_link "Legacy Ops" }

      assert_selector SIDEBAR, visible: true, text: "Retired 1 Feb"
      screenshot("retired_top_level_unit_phone")
      assert_no_sideways_overflow
    end

    should "say when reporting-line changes couldn't be loaded, with no sideways scroll" do
      change_brooks_line
      sign_in_as(@admin_user)

      with_slow_reporting_lines do
        visit tenant_org_graph_path(unit: @org[:payments])
        assert_selector "#org-graph-unit", text: "Payments"
      end
      toggle_activity_panel

      assert_selector SIDEBAR, visible: true, text: Views::Tenant::OrgGraph::ActivitySidebar::LINES_UNAVAILABLE
      screenshot("reporting_lines_unavailable_phone")
      assert_no_sideways_overflow
    end

    should "show no later page when reporting-line changes couldn't be loaded, with no sideways scroll" do
      sign_in_as(@admin_user)

      with_slow_reporting_lines do
        visit tenant_org_graph_path(unit: @org[:payments], activity_page: 2)
        assert_selector "#org-graph-unit", text: "Payments"
      end
      toggle_activity_panel

      assert_selector SIDEBAR, visible: true, text: Views::Tenant::OrgGraph::ActivitySidebar::PAGE_UNAVAILABLE
      screenshot("later_page_unavailable_phone")
      assert_no_sideways_overflow
    end

    should "change a whole group back from the panel once a part changed back alone was restored" do
      restore_cyrils_move
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      wait_for_stimulus "activity-pane"

      toggle_activity_panel
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      assert_restored_part_points_to_its_restoration
      assert_no_sideways_overflow
      change_restored_group_back
    end

    should "start closed, open over the unit, close on Back, and change an entry back from it" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector "#org-graph-unit", text: "Platform"
      wait_for_stimulus "activity-pane"
      assert_no_selector SIDEBAR, visible: true
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_no_sideways_overflow
      assert_no_stolen_taps

      toggle_activity_panel
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      screenshot("activity_sidebar_phone")
      assert_no_sideways_overflow
      assert_no_stolen_taps

      page.go_back
      assert_no_selector SIDEBAR, visible: true
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_selector "#org-graph-unit", text: "Platform"

      toggle_activity_panel
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      click_selector_with_js_fallback(change_back_button("entry_id", brook_added.id), expect_text: "Changed back.")
      within(SIDEBAR) { assert_text "Removed Brook Tamsin" }
    end

    should "open a retired sub-unit's activity in the panel and change its retirement back, with no sideways scroll" do
      retire_payments
      sign_in_as(@admin_user)
      visit tenant_org_retired_unit_path(@org[:payments])
      assert_selector "#org-graph-unit", text: "Checkout"
      toggle_activity_panel

      assert_selector SIDEBAR, visible: true, text: "Retired 1 Mar"
      screenshot("retired_unit_activity_phone")
      assert_no_sideways_overflow

      click_selector_with_js_fallback(change_back_button("cause_id", "retire-payments"), expect_text: "Changed back.")
      assert_selector "#org-graph-unit", text: "Payments"
    end

    should "say how many last days a retirement's change back will leave, with no sideways scroll" do
      ada_kept_back
      sign_in_as(@admin_user)
      visit tenant_org_retired_unit_path(@org[:payments])
      toggle_activity_panel

      assert_selector SIDEBAR, visible: true, text: "1 last day will stay where it is."
      screenshot("ends_kept_preview_phone")
      assert_no_sideways_overflow
    end

    should "show a unit brought back, and say so in the panel, with no sideways scroll" do
      retire_payments
      change_payments_back
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:payments])
      assert_selector "#unit-#{@org[:payments]}", text: "Ada Quill"
      assert_no_sideways_overflow

      toggle_activity_panel
      assert_selector SIDEBAR, visible: true, text: "brought the unit back"
      screenshot("unit_brought_back_phone")
      assert_no_sideways_overflow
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

      page.go_back
      assert_selector "#org-graph-unit", text: "Platform"
      wait_for_stimulus "activity-pane"
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_no_selector SIDEBAR, visible: true
    end

    should "close the panel on a tap of the jump to the people in no team, staying on the unit" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector "#org-graph-unit", text: "Platform"
      toggle_activity_panel
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"

      tap_outside_panel("nav[aria-labelledby='org-graph-tree-label'] a[href^='#']")
      assert_no_selector SIDEBAR, visible: true
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_selector "#org-graph-unit", text: "Platform"
      assert_includes current_url, "sidebar=closed"
    end

    should "keep the comparison a tap on Compare starts while the panel is open" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector "#org-graph-unit", text: "Platform"
      click_selector_with_js_fallback("#org-graph-comparison summary", expect_selector: "#comparison-from")
      js_fill_in "#comparison-from", with: (Date.current - 30).iso8601
      toggle_activity_panel
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"

      tap_outside_panel("#org-graph-comparison button[type='submit']")
      assert_text "What changed"
      assert_no_selector SIDEBAR, visible: true
      assert_includes current_url, "from="

      page.go_back
      assert_no_text "What changed"
      wait_for_stimulus "activity-pane"
      assert_selector "#{TOGGLE}[aria-expanded='false']"
      assert_no_selector SIDEBAR, visible: true
    end

    should "open the panel when the window widens, if the viewer never chose" do
      sign_in_as(@admin_user)
      visit tenant_org_graph_path(unit: @org[:platform])
      assert_selector "#org-graph-unit", text: "Platform"
      wait_for_stimulus "activity-pane"
      assert_no_selector SIDEBAR, visible: true

      resize_page_to(*DESKTOP_SIZE)
      assert_selector SIDEBAR, visible: true, text: "Moved 2 people in"
      assert_selector "#{TOGGLE}[aria-expanded='true']"
    end
  end

  private

  def retire_payments
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .set_membership(@org[:ada].id, @org[:payments], provider: "espalia", effective_on: "2026-02-01", allocation: 0.5)
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: "retire-payments")
                                       .retire_unit(@org[:payments], effective_on: "2026-03-01")
    end
  end

  # Payments's structure is withdrawn as it retires, and Platform's holds Lane for a day after.
  # With a lane, a unit of Lane retires with Payments, in the same change.
  def retire_payments_after_lane_was_held(with_a_lane: false)
    ActsAsTenant.with_tenant(@tenant) do
      tenant_user = TenantUser.find_by!(user: @admin_user)
      admin = OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil))
      lane, bay = Array.new(2) { SecureRandom.uuid_v7 }
      admin.declare_structure(@org[:payments], levels: [ { level_id: lane, name: "Lane", parent_level_ids: [], top: true },
                                                         { level_id: bay, name: "Bay", parent_level_ids: [], top: true } ],
                                               conversion: {}, effective_on: "2026-02-15")
      admin.declare_structure(@org[:platform], levels: [ { level_id: SecureRandom.uuid_v7, name: "Band", parent_level_ids: [], top: true } ],
                                               conversion: {}, effective_on: "2026-02-15")
      retiring = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: "retire-payments")
      if with_a_lane
        kiosk = SecureRandom.uuid_v7
        admin.create_unit(kiosk, "Kiosk", level_id: lane, parent_id: @org[:payments], effective_on: "2026-02-15")
        retiring.retire_unit(kiosk, effective_on: "2026-03-01")
      end
      retiring.retire_unit(@org[:payments], effective_on: "2026-03-01")
      admin.add_level(lane, "Lane", effective_on: "2026-03-02", structure_unit_id: @org[:platform])
      admin.remove_level(lane, effective_on: "2026-03-03", structure_unit_id: @org[:platform])
    end
  end

  def payments_type_names
    ActsAsTenant.with_tenant(@tenant) { OrgTaxonomyLevel.where(structure_unit_id: @org[:payments]).order(:position).pluck(:name) }
  end

  def retire_legacy_ops
    ActsAsTenant.with_tenant(@tenant) do
      legacy = SecureRandom.uuid_v7
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.create_unit(legacy, "Legacy Ops", level_id: @org[:department], provider: "hibob", external_ref: "dept-900", effective_on: "2026-01-01")
      structure.retire_unit(legacy, provider: "hibob", effective_on: "2026-02-01")
    end
  end

  # Brought back through the handler MCP uses, so a test can start with the unit already back.
  # Ada leaves Payments before it retires; her leaving moves past the
  # retirement, which holds her last day back, then before it again.
  def ada_kept_back
    ActsAsTenant.with_tenant(@tenant) do
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people.set_membership(@org[:ada].id, @org[:payments], provider: "espalia", effective_on: "2026-02-01", allocation: 0.5)
      people.leave(@org[:ada].id, provider: "espalia", effective_on: "2026-02-15")
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id: "retire-payments")
                                       .retire_unit(@org[:payments], effective_on: "2026-03-01")
      people.leave(@org[:ada].id, provider: "espalia", effective_on: "2026-03-20")
      people.leave(@org[:ada].id, provider: "espalia", effective_on: "2026-02-20")
    end
  end

  def change_payments_back
    ActsAsTenant.with_tenant(@tenant) do
      admin = TenantUser.find_by!(user: @admin_user)
      OrgGraph::ChangeBackHandler.new(actor: AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: nil))
                                 .change_back_group("retire-payments")
    end
  end

  def toggle_activity_panel
    wait_for_stimulus "activity-pane"
    page.execute_script("document.querySelector(arguments[0]).click()", TOGGLE)
  end

  def tap_outside_panel(selector)
    page.execute_script("document.querySelector(arguments[0]).click()", selector)
  end
end
