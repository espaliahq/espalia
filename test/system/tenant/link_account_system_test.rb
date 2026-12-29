# frozen_string_literal: true

require "application_system_test_case"

# An admin opens an account refused for the person it stood for, and links
# it to someone here, takes its admin role back or removes it (#994, #1031).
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

    should "let an admin take an admin role back from a refused account at #{width} width" do
      @account.update_columns(role: "admin")
      resize_page_to(*size) if size
      sign_in_as(@admin_user)
      visit tenant_user_path(@account)

      click_on "Demote to member"

      assert_text "Tenant role updated."
      assert_button "Promote to admin", disabled: true
      assert_text "Link this account to a person here to make it an admin."
      assert @account.reload.member?
    end

    should "let an admin open an account whose email names a leaver, and see why it can't sign in, at #{width} width" do
      other = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, email: "left.us@example.com", status: "inactive")
        FactoryBot.create(:tenant_user, tenant: @tenant, person: nil, user: FactoryBot.create(:user, email: "left.us@example.com"))
      end
      resize_page_to(*size) if size
      sign_in_as(@admin_user)
      visit tenant_user_path(other)

      assert_current_path tenant_user_path(other)
      assert_text "The person whose email this account signs in with has left, so it can't sign in here."
      assert_button "Promote to admin", disabled: true
      assert_text "Link this account to a person here to make it an admin."
      assert_button "Link account"
      assert_button "Remove account"
      screenshot("link_account_leaver_address_#{width}")
      assert_nil other.reload.person_id
    end

    should "let an admin open a mistyped invite's page and remove it, at #{width} width" do
      typo = ActsAsTenant.with_tenant(@tenant) do
        FactoryBot.create(:tenant_user, tenant: @tenant, person: nil, user: FactoryBot.create(:user, email: "jane.doe@exmaple.com"))
      end
      resize_page_to(*size) if size
      sign_in_as(@admin_user)
      visit tenant_user_path(typo)

      assert_text "This account has no person here yet"
      assert_no_text "Framework involvement"
      assert_nil typo.reload.person_id
      screenshot("mistyped_invite_#{width}")

      auto_confirm { click_button_with_js_fallback("Remove account", expect_text: "Account removed.") }

      assert_not TenantUser.exists?(typo.id)
      assert_not ActsAsTenant.with_tenant(@tenant) { Person.exists?(email: "jane.doe@exmaple.com") }
    end

    should "let an admin remove a refused account at #{width} width" do
      resize_page_to(*size) if size
      sign_in_as(@admin_user)
      visit tenant_user_path(@account)

      assert_text "Its login stays for any other organisation."
      assert_selector "form[data-turbo-confirm='Remove moved.away@example.com from this organisation?']"
      auto_confirm { click_button_with_js_fallback("Remove account", expect_text: "Account removed.") }

      assert_current_path tenant_users_path
      assert_no_text "moved.away@example.com"
      screenshot("remove_account_removed_#{width}")
      assert_not TenantUser.exists?(@account.id)
    end
  end
end
