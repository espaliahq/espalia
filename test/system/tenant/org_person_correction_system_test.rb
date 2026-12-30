# frozen_string_literal: true

require "application_system_test_case"

# Correcting a return date and a start date from the person drawer ([#1035](https://github.com/espaliahq/espalia/issues/1035)).
class Tenant::OrgPersonCorrectionSystemTest < ApplicationSystemTestCase
  include OrgGraphFixture
  include OlderOrgGraphStreams

  setup do
    @tenant = FactoryBot.create(:tenant, org_graph_people_projected_at: Time.current)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      admin = FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      @org = build_org_graph(@tenant)
      context = AuthorizationContext.new(user: @admin_user, tenant_user: admin, person: admin.person)
      Operations::OrgGraph::RecordLeaving.call(context:, params: { person_id: @org[:brook].id, effective_on: (@tenant.today - 10).iso8601 })
      Operations::OrgGraph::RecordReturn.call(context:, params: { person_id: @org[:brook].id, effective_on: (@tenant.today - 5).iso8601 })
    end
  end

  def held = ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.load_person(@org[:brook].id) }

  def open_person(name, unit: :checkout)
    visit tenant_org_graph_path(unit: @org[unit])
    assert_selector "#org-graph-unit", text: unit.to_s.capitalize
    click_link_with_js_fallback name, expect_selector: "#org-graph-drawer-title"
    wait_for_stimulus "effective-date"
  end

  def day(date) = date.strftime("%-d %b %Y")

  def assert_correction_in_organisation_activity
    sidebar = "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}"
    visit tenant_org_graph_path(unit: @org[:checkout])
    wait_for_stimulus "activity-pane"
    unless page.has_css?(sidebar, wait: 2)
      page.execute_script("document.querySelector(arguments[0]).click()", "button[aria-controls='#{sidebar.delete_prefix('#')}']")
    end
    corrected = "Corrected Brook Tamsin's return from #{day(@tenant.today - 5)} to #{day(@tenant.today - 3)}"
    click_with_retry(expect_text: corrected) { within(sidebar) { click_link "Organisation activity" } }
    within(sidebar) { assert_text "Marked Brook Tamsin as returned on #{day(@tenant.today - 5)}" }
    screenshot("return_corrected_in_activity")
  end

  def correct_both
    sign_in_as(@admin_user)
    open_person("Brook Tamsin")
    find("#org-person-return summary", text: "Correct the return date…").click
    within("#org-person-return") { assert_text "It can't go before the leaving it followed" }
    screenshot("return_correction_open")
    js_fill_in "Return date", with: (@tenant.today - 3).iso8601
    click_button_with_js_fallback "Correct Brook Tamsin's return", expect_text: "Moved Brook Tamsin's return to"
    assert_equal @tenant.today - 3, held.returned_on
    assert_no_selector "#org-person-start"
    assert_correction_in_organisation_activity

    open_person("Cyril Moss")
    find("#org-person-start summary", text: "Correct the start date…").click
    within("#org-person-start") { assert_text "Corrects the day Cyril Moss started." }
    screenshot("start_correction_open")
    js_fill_in "Start date", with: "2025-12-01"
    click_button_with_js_fallback "Correct Cyril Moss's start date", expect_text: "Changed Cyril Moss's start date to"
    screenshot("start_corrected")
    assert_equal Date.new(2025, 12, 1), ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.load_person(@org[:cyril].id) }.recorded_start
  end

  # A sync's return today cancels a leaving recorded for later (#1169): until
  # that leaving's day has passed, the return has no date to correct.
  def offer_a_cancelling_returns_correction_once_its_leaving_has_passed
    ActsAsTenant.with_tenant(@tenant) do
      append_leaving_only_older_streams_hold(@org[:dot].id, effective_on: (@tenant.today + 20).iso8601)
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .sync_person(@org[:dot].id, provider: "espalia", effective_on: @tenant.today.iso8601, employment_status: "employed")
    end
    sign_in_as(@admin_user)
    leaving_day = @tenant.today + 20
    travel_to(leaving_day) do
      open_person("Dot Fennick", unit: :payments)
      assert_no_selector "#org-person-return"
      screenshot("cancelling_return_on_its_leaving_day")
    end
    travel_to(leaving_day + 1) do
      open_person("Dot Fennick", unit: :payments)
      find("#org-person-return summary", text: "Correct the return date…").click
      within("#org-person-return") do
        assert_text "It can't go before the leaving it followed on #{day(leaving_day)}"
        assert_text "even when the return held now came first and cancelled it"
        assert_equal (leaving_day + 1).iso8601, find_field("Return date").value
      end
      screenshot("cancelling_return_after_its_leaving_day")
      click_button_with_js_fallback "Correct Dot Fennick's return", expect_text: "Moved Dot Fennick's return to"
      assert_equal leaving_day + 1, ActsAsTenant.with_tenant(@tenant) { OrgGraph::Repository.new.load_person(@org[:dot].id) }.returned_on
    end
  end

  context "at desktop width" do
    setup { resize_page_to(*DESKTOP_SIZE) }

    should "offer a cancelling return's correction only once its leaving's day has passed" do
      offer_a_cancelling_returns_correction_once_its_leaving_has_passed
    end

    should "correct a return, offer no start correction after it, and correct a start for someone never away" do
      correct_both
    end
  end

  context "at phone width" do
    setup { resize_page_to(*MOBILE_SIZE) }

    should "offer a cancelling return's correction only once its leaving's day has passed" do
      offer_a_cancelling_returns_correction_once_its_leaving_has_passed
    end

    should "correct a return, offer no start correction after it, and correct a start for someone never away" do
      correct_both
    end
  end
end
