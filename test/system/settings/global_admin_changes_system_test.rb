# frozen_string_literal: true

require "application_system_test_case"

class Settings::GlobalAdminChangesSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, name: "Acme Corp")
    @admin = FactoryBot.create(:user, password: "password123", global_admin: true)
    @member = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin, role: :admin)
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @member, role: :admin)
    end
    @member.update!(global_admin: true, global_admin_source: "console")
    @member.update!(global_admin: false, global_admin_source: "console")
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |name, size|
    context "on #{name}" do
      setup { resize_page_to(*size) }

      should "open the audit from the user menu and show who changed and when" do
        sign_in_as(@admin)
        visit root_path
        open_dropdown(scope: "#user-menu")
        click_link_with_js_fallback("Global admin audit", expect_text: "A global admin is an admin in every workspace")

        within("#global-admin-changes") do
          assert_selector "li", count: 3
          assert_selector "li:first-child", text: "No longer a global admin"
          assert_selector "li:first-child", text: @member.email
          assert_text "Changed by hand"
          assert_text "Made a global admin"
        end
        assert page.evaluate_script("document.documentElement.scrollWidth <= window.innerWidth"), "the page scrolls sideways"
        screenshot("#{name}_audit")
      end
    end
  end

  should "leave the link out of the menu for a tenant admin who is not a global admin" do
    sign_in_as(@member)
    visit root_path
    open_dropdown(scope: "#user-menu")

    assert_selector "[role='menu'] a", text: "AI assistants", visible: true
    assert_no_selector "[role='menu'] a", text: "Global admin audit"
  end
end
