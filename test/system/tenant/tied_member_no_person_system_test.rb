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

  [ [ "desktop", nil ], [ "mobile", MOBILE_SIZE ] ].each do |width, size|
    should "let an admin take an admin role back from a member with no person at #{width} width" do
      @member.update_columns(role: "admin")
      resize_page_to(*size) if size
      sign_in_as(@admin_user)
      visit tenant_user_path(@member)
      screenshot("tied_member_no_person_#{width}")

      assert_current_path tenant_user_path(@member)
      assert_text "new.address@example.com"
      assert_text "This account has no person here yet, so it can't hold framework roles."
      assert_no_text "Add a framework collaborator role"

      click_on "Demote to member"

      assert_text "Tenant role updated."
      assert_button "Promote to admin"
      assert @member.reload.member?
      assert_nil @member.person_id
    end
  end
end
