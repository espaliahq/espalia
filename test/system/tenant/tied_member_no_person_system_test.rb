# frozen_string_literal: true

require "application_system_test_case"

class TiedMemberNoPersonSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin,
                                      person: FactoryBot.create(:person, tenant: @tenant))
      @holder = FactoryBot.create(:person, tenant: @tenant, email: "first.address@example.com")
      @member = FactoryBot.create(:tenant_user, tenant: @tenant, user: FactoryBot.create(:user, email: "new.address@example.com"), person: nil)
    end
    @member.update_columns(tied_person_id: @holder.id)
  end

  should "tell an admin a tied member has no person yet at desktop width" do
    sign_in_as(@admin_user)
    visit tenant_user_path(@member)
    screenshot("tied_member_no_person_desktop")

    assert_current_path tenant_users_path
    assert_text "This account has no person here yet, so it can't be changed."
    assert_text "It links to its person once their email matches the one it signs in with."
    assert_no_text "no longer here"
  end

  should "tell an admin a tied member has no person yet at mobile width" do
    resize_page_to(*MOBILE_SIZE)
    sign_in_as(@admin_user)
    visit tenant_user_path(@member)
    screenshot("tied_member_no_person_mobile")

    assert_text "This account has no person here yet, so it can't be changed."
  end
end
