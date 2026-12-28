# frozen_string_literal: true

require "application_system_test_case"

# An admin opens an account refused for the person it stood for, and links
# it to someone here (#994, #1031).
class LinkAccountSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin,
                                      person: FactoryBot.create(:person, tenant: @tenant))
      leaver = FactoryBot.create(:person, tenant: @tenant, status: "inactive")
      @chosen = FactoryBot.create(:person, tenant: @tenant, name: "Rowan Okafor")
      @account = FactoryBot.create(:tenant_user, tenant: @tenant, person: nil,
                                                 user: FactoryBot.create(:user, email: "moved.away@example.com"))
      @account.update_columns(tied_person_id: leaver.id)
    end
  end

  [ [ "desktop", nil ], [ "mobile", MOBILE_SIZE ] ].each do |width, size|
    should "let an admin see a refused account and link it to a person at #{width} width" do
      resize_page_to(*size) if size
      sign_in_as(@admin_user)
      visit tenant_user_path(@account)

      assert_current_path tenant_user_path(@account)
      assert_text "moved.away@example.com"
      assert_text "Email and password"
      assert_text "This account stood for someone who has left"
      assert_button "Promote to admin", disabled: true
      screenshot("link_account_refused_#{width}")

      fill_in "Link to a person", with: "Rowan"
      click_on "Rowan Okafor"
      click_on "Link account"

      assert_text "Account linked."
      assert_selector "h1, h2", text: "Rowan Okafor"
      assert_text "Framework involvement"
      screenshot("link_account_linked_#{width}")
      assert_equal @chosen.id, @account.reload.person_id
    end
  end
end
