# frozen_string_literal: true

require "application_system_test_case"

class IntegrationsSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config)
    @admin_user  = FactoryBot.create(:user, password: "password123")
    @member_user = FactoryBot.create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)

      FactoryBot.create(:person,
        tenant: @tenant,
        name: "Alice Engineer",
        email: "alice@example.com",
        job_title: "Software Engineer",
        department: "Engineering",
        hris_source: "hibob",
        status: "active"
      )
      FactoryBot.create(:person,
        tenant: @tenant,
        name: "Bob NoMatch",
        email: "bob@example.com",
        job_title: "Galactic Architect",
        department: "Research",
        hris_source: "hibob",
        status: "active"
      )
    end

    page.driver.browser.manage.window.resize_to(*DESKTOP_SIZE)
  end

  context "as a tenant admin" do
    should "show Admin link in the navbar" do
      sign_in @admin_user
      visit root_path
      screenshot("admin_navbar")

      assert_link "Admin"
      assert_no_link "Integrations" # surfaced inside /tenant, not the top nav
    end

    should "render the integrations index page" do
      sign_in @admin_user
      visit tenant_integrations_path
      screenshot("integrations_index")

      assert_text "HRIS"
      assert_text "HiBob"
      assert_text "Active"
    end

    should "render the HRIS detail page with config, mappings, and people" do
      sign_in @admin_user
      visit tenant_integration_path("hris")
      screenshot("integrations_hris_show")

      assert_text "HRIS Integration"
      assert_text "Configuration"
      assert_text "Role Mappings"
      assert_text "Imported People"

      # Configuration values — DescriptionList terms are CSS-uppercased
      assert_text "PROVIDER"
      assert_text "SYNC ENABLED"
      assert_text "HiBob"

      # Mapping table — seeded with Software Engineer → E
      assert_text "Software Engineer"
      assert_text "Engineering Manager"

      # People table
      assert_text "Alice Engineer"
      assert_text "alice@example.com"
      assert_text "Engineering"
      assert_text "Bob NoMatch"
      assert_text "Galactic Architect"
      assert_text "Research"
      assert_text "Unmapped title"
    end

    should "show Sync now button" do
      @tenant.update_columns(org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
      sign_in @admin_user
      visit tenant_integration_path("hris")

      assert_button "Sync now"
    end

    should "save the HRIS connection through the form without echoing the token" do
      sign_in @admin_user
      visit tenant_integration_path("hris")
      assert_text "Connection settings"
      screenshot("hris_connection_form")

      js_fill_in "API token", with: "tok-system-test-secret"
      js_fill_in "Webhook secret", with: "hook-system-test-secret"
      click_button_with_js_fallback "Save connection", expect_text: "HRIS connection saved."

      screenshot("hris_connection_saved")
      assert_selector "label[for='hris_connection_webhook_secret']", text: /Stored/
      assert_equal Views::Integrations::Concerns::SettingsFields::SECRET_PLACEHOLDER,
                   find_field("Webhook secret")[:placeholder]
      assert_equal "", find_field("API token").value
      assert_equal "", find_field("Webhook secret").value
      assert_no_text "tok-system-test-secret"
      assert_no_text "hook-system-test-secret"
    end

    should "disconnect the HRIS through the danger dialog" do
      sign_in @admin_user
      visit tenant_integration_path("hris")
      assert_text "Connection settings"

      click_button_with_js_fallback "Disconnect\u2026", expect_text: "a reconnect only needs new credentials"
      screenshot("hris_disconnect_modal")
      click_button_with_js_fallback "Disconnect HRIS", expect_text: "HRIS disconnected."

      assert_selector "label[for='hris_connection_api_token']", text: /Not set/
      assert_no_button "Disconnect\u2026"
      assert_text "Software Engineer" # the mappings survive
      screenshot("hris_disconnected")
    end

    should "show the message when the connection does not validate" do
      sign_in @admin_user
      visit tenant_integration_path("hris")
      assert_text "Connection settings"

      page.execute_script(<<~JS)
        document.getElementById("hris_connection_provider")
          .insertAdjacentHTML("beforeend", "<option value='workday' selected>Workday</option>")
      JS
      click_button_with_js_fallback "Save connection", expect_text: "The connection could not be saved."

      assert_text "Provider is not included in the list"
    end
  end

  context "as a tenant member" do
    should "not show Admin link in the navbar" do
      sign_in @member_user
      visit root_path
      screenshot("member_navbar")

      assert_no_link "Admin"
      assert_no_link "Integrations"
    end

    should "redirect away from /tenant/integrations with unauthorized flash" do
      sign_in @member_user
      visit tenant_integrations_path
      screenshot("member_denied")

      # Denied access redirects to the Home dashboard, which shows the flash.
      assert_current_path root_path
      assert_text "You are not authorized to perform this action"
    end
  end

  context "mobile viewport" do
    setup { page.driver.browser.manage.window.resize_to(*MOBILE_SIZE) }

    should "expose Admin link via the mobile sidebar for admins" do
      sign_in @admin_user
      visit root_path
      toggle_sidebar
      screenshot("mobile_sidebar_admin")

      assert_link "Admin"
    end

    should "not expose Admin link via the mobile sidebar for members" do
      sign_in @member_user
      visit root_path
      toggle_sidebar
      screenshot("mobile_sidebar_member")

      assert_no_link "Admin"
    end

    should "save the HRIS connection form at phone width" do
      sign_in @admin_user
      visit tenant_integration_path("hris")
      assert_text "Connection settings"
      assert_no_sideways_overflow
      screenshot("mobile_hris_connection_form")

      js_fill_in "Service user id", with: "svc-mobile"
      click_button_with_js_fallback "Save connection", expect_text: "HRIS connection saved."
    end
  end

  private

  def sign_in(user)
    sign_in_as(user)
  end
end
