# frozen_string_literal: true

require "application_system_test_case"

class SoleAdminAlertSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin,
                                      person: FactoryBot.create(:person, tenant: @tenant))
      FactoryBot.create(:tenant_user, tenant: @tenant, person: FactoryBot.create(:person, tenant: @tenant))
    end
  end

  should "tell the only admin on the members page at desktop width" do
    sign_in_as(@admin_user)
    visit tenant_users_path
    screenshot("sole_admin_alert_desktop")

    within("[data-sole-admin]") do
      assert_text "You're the only admin of this organisation"
      assert_text "Open a member to make them an admin too."
    end
  end

  should "tell the only admin on the members page at mobile width" do
    resize_page_to(*MOBILE_SIZE)
    sign_in_as(@admin_user)
    visit tenant_users_path
    screenshot("sole_admin_alert_mobile")

    assert_selector "[data-sole-admin]", text: "You're the only admin of this organisation"
  end
end
