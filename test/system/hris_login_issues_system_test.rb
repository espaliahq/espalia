# frozen_string_literal: true

require "application_system_test_case"

# A login that couldn't move with its person's new address is listed for
# admins on the HRIS page, by the person's name only.
class HrisLoginIssuesSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config)
    @admin_user = FactoryBot.create(:user)
    login = FactoryBot.create(:user, email: "first@example.com")
    FactoryBot.create(:user, email: "renamed@example.com")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      @person = FactoryBot.create(:person, tenant: @tenant, name: "Pat Example", email: "first@example.com")
      FactoryBot.create(:tenant_user, tenant: @tenant, user: login, person: @person)
      @person.update!(email: "renamed@example.com")
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    should "list the person whose sign-in waits to be settled, at #{viewport}" do
      page.driver.browser.manage.window.resize_to(*size)
      sign_in_as(@admin_user)

      visit tenant_integration_path("hris")

      within("#login-issues") do
        assert_text "Sign-ins to settle"
        within("tr[data-login-issue='#{@person.id}']") { assert_text "Pat Example" }
        assert_no_text "example.com"
      end
      assert_no_sideways_overflow
    end
  end
end
