# frozen_string_literal: true

require "application_system_test_case"
require_relative "../../support/rebuild_lock"

# Marking someone as left while a structure rebuild holds the person drawer
# ([#1118](https://github.com/espaliahq/espalia/issues/1118)): opening them lands on the leaving page instead.
class Tenant::OrgPersonLeavingPageSystemTest < ApplicationSystemTestCase
  include OrgGraphFixture
  include RebuildLock

  setup do
    @tenant = FactoryBot.create(:tenant, org_graph_people_projected_at: Time.current)
    @admin_user = FactoryBot.create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
    end
    @org = build_org_graph(@tenant)
  end

  def mark_brook_left_mid_rebuild
    sign_in_as(@admin_user)
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      visit tenant_org_person_path(@org[:brook])
      assert_current_path new_tenant_org_person_leaving_path(@org[:brook])
      assert_text "The Org Graph is being rebuilt; try again in a minute."
      assert_selector "h2", text: "Record a leaving"
      assert_text "Brook Tamsin loses access to Espalia at once"
      screenshot("leaving_page")

      js_fill_in "Leaving date", with: (@tenant.today - 1).iso8601
      click_button_with_js_fallback "Mark Brook Tamsin as left", expect_text: "Marked Brook Tamsin as left on"
      assert_text "Brook Tamsin is marked as left on"
      assert_no_field "Leaving date"
      screenshot("leaving_recorded")
    end
    assert_equal "inactive", @org[:brook].reload.status
  end

  context "at desktop width" do
    setup { resize_page_to(*DESKTOP_SIZE) }

    should "send an admin opening someone mid-rebuild to the leaving page, and mark them as left there" do
      mark_brook_left_mid_rebuild
    end
  end

  context "at mobile width" do
    setup { resize_page_to(*MOBILE_SIZE) }

    should "send an admin opening someone mid-rebuild to the leaving page, and mark them as left there" do
      mark_brook_left_mid_rebuild
    end
  end
end
