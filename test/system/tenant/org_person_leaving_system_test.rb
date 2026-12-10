# frozen_string_literal: true

require "application_system_test_case"

# Marking someone Espalia holds as left, and back, from the person drawer ([#700](https://github.com/espaliahq/espalia/issues/700)).
class Tenant::OrgPersonLeavingSystemTest < ApplicationSystemTestCase
  include OrgGraphFixture

  setup do
    @tenant = FactoryBot.create(:tenant, org_graph_people_projected_at: Time.current)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
    end
    @org = build_org_graph(@tenant)
  end

  def status_of(person) = @org[person].reload.status

  def last_leaving_date(person)
    ActsAsTenant.with_tenant(@tenant) do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[person].id))
           .of_type(OrgGraph::Events::PersonLeft).last.data[:effective_on]
    end
  end

  def open_brook
    sign_in_as(@admin_user)
    visit tenant_org_graph_path(unit: @org[:checkout])
    assert_selector "#org-graph-unit", text: "Checkout"
    click_link_with_js_fallback "Brook Tamsin", expect_selector: "#org-graph-drawer-title"
    wait_for_stimulus "effective-date"
  end

  def mark_left(on:)
    find("#org-person-status summary", text: "Mark as left…").click
    within("#org-person-status") { assert_text "loses access to Espalia at once" }
    js_fill_in "Leaving date", with: on
    click_button_with_js_fallback "Mark Brook Tamsin as left", expect_text: "Marked Brook Tamsin as left on"
  end

  context "at desktop width" do
    setup { page.driver.browser.manage.window.resize_to(*DESKTOP_SIZE) }

    should "mark someone as left on a chosen date, then as returned" do
      open_brook
      within("#org-graph-drawer") { assert_text "Employment" }
      screenshot("leaving_closed")
      find("#org-person-status summary", text: "Mark as left…").click
      assert_selector "#org-person-status[open]"
      assert_field "Leaving date"
      screenshot("leaving_open")
      find("#org-person-status summary").click
      assert_no_selector "#org-person-status[open]"

      mark_left(on: (@tenant.today - 3).iso8601)
      assert_equal "inactive", status_of(:brook)
      assert_equal (@tenant.today - 3).iso8601, last_leaving_date(:brook)

      find("#org-person-status summary", text: "Mark as returned…").click
      within("#org-person-status") { assert_text "Their teams and cycles don't come back" }
      screenshot("return_open")
      click_button_with_js_fallback "Mark Brook Tamsin as returned", expect_text: "Marked Brook Tamsin as returned on"
      assert_equal "active", status_of(:brook)
    end

    should "mark someone as left with the drawer's own date left empty, as the leaving carries its own" do
      open_brook
      js_fill_in "Changes take effect", with: ""

      mark_left(on: (@tenant.today - 1).iso8601)

      assert_equal (@tenant.today - 1).iso8601, last_leaving_date(:brook)
    end

    should "show the reason a leaving is refused in the drawer" do
      open_brook
      find("#org-person-status summary", text: "Mark as left…").click
      js_fill_in "Leaving date", with: (@tenant.today - 8.years).iso8601
      click_button_with_js_fallback "Mark Brook Tamsin as left", expect_selector: "#org-person-alert"
      within("#org-person-alert") { assert_text "the earliest leaving date is" }
      assert_equal "active", status_of(:brook)
    end

    should "offer a manager who isn't an admin or editor no control" do
      manager_user = FactoryBot.create(:user, password: "password123")
      ActsAsTenant.with_tenant(@tenant) do
        manager = FactoryBot.create(:person, tenant: @tenant, name: "Hale Brindle")
        FactoryBot.create(:tenant_user, tenant: @tenant, user: manager_user, person: manager, role: :member)
        @org[:dot].update!(manager:)
      end
      sign_in_as(manager_user)
      visit tenant_org_graph_path(unit: @org[:payments])
      click_link_with_js_fallback "Dot Fennick", expect_selector: "#org-graph-drawer-title"

      within("#org-graph-drawer") do
        assert_text "Teams"
        assert_no_text "Mark as left"
      end
    end
    should "mark someone as left from a drawer with no team forms and so no date of its own" do
      tenant = FactoryBot.create(:tenant, org_graph_people_projected_at: Time.current)
      admin = FactoryBot.create(:user, password: "password123")
      person = ActsAsTenant.with_tenant(tenant) do
        FactoryBot.create(:tenant_user, tenant:, user: admin, role: :admin, person: FactoryBot.create(:person, tenant:))
        FactoryBot.create(:person, tenant:, name: "Juno Marsh").tap do |juno|
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .record_person(juno.id, provider: "espalia", effective_on: tenant.today.iso8601, employment_status: "employed")
        end
      end
      sign_in_as(admin)
      visit tenant_org_person_path(person)
      wait_for_stimulus "effective-date"
      assert_no_field "Changes take effect"

      execute_script(<<~JS)
        window.stimulusErrors = []
        Stimulus.handleError = (error, message) => window.stimulusErrors.push(message)
      JS
      find("#org-person-status summary", text: "Mark as left…").click
      click_button_with_js_fallback "Mark Juno Marsh as left", expect_text: "Mark as returned…"

      assert_equal "inactive", person.reload.status
      assert_empty evaluate_script("window.stimulusErrors")
    end
  end

  context "at phone width" do
    setup { page.driver.browser.manage.window.resize_to(*MOBILE_SIZE) }

    should "mark someone as left and back from the drawer" do
      open_brook
      wait_for_stimulus "drawer-isolation"
      find("#org-person-status summary", text: "Mark as left…").click
      assert_selector "#org-person-status[open]"
      assert_field "Leaving date"
      assert_no_sideways_overflow
      screenshot("leaving_phone")
      find("#org-person-status summary").click
      assert_no_selector "#org-person-status[open]"

      mark_left(on: @tenant.today.iso8601)
      assert_equal "inactive", status_of(:brook)

      find("#org-person-status summary", text: "Mark as returned…").click
      assert_no_sideways_overflow
      click_button_with_js_fallback "Mark Brook Tamsin as returned", expect_text: "Marked Brook Tamsin as returned on"
      assert_equal "active", status_of(:brook)
    end
  end
end
