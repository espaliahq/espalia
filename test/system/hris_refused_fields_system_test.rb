# frozen_string_literal: true

require "application_system_test_case"

# A stored level or fact field the sync leaves out is listed on the HRIS page,
# by setting, field label and id, so an admin knows to choose a work field.
class HrisRefusedFieldsSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config)
    @admin_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      HrisSyncIssue.create!(provider: "hibob", kind: "refused_field", setting: "level_field", field_id: "payroll.salary.base",
                            field_label: "Salary", first_seen_on: Date.new(2026, 12, 1), last_seen_on: Date.new(2026, 12, 8))
      HrisSyncIssue.create!(provider: "hibob", kind: "refused_field", setting: "fact:country",
                            field_id: "work.customColumns.column_gone", first_seen_on: Date.new(2026, 12, 2), last_seen_on: Date.new(2026, 12, 8))
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    context "at #{viewport}" do
      setup do
        page.driver.browser.manage.window.resize_to(*size)
        sign_in_as(@admin_user)
        visit tenant_integration_path("hris")
      end

      should "name each setting and the field it leaves out" do
        within("#refused-fields") do
          assert_text "Fields the sync leaves out"
          assert_text "that aren't a work field of a list or text type"
          within("tr[data-refused-field='level_field']") do
            assert_text "Level"
            assert_text "Salary"
            assert_text "payroll.salary.base"
            assert_text "8 Dec 2026"
          end
          within("tr[data-refused-field='fact:country']") do
            assert_text "Site's country"
            assert_text "No longer listed"
            assert_text "work.customColumns.column_gone"
          end
        end
        assert_no_sideways_overflow
      end
    end
  end

  should "show the first seen day on a desktop's table" do
    page.driver.browser.manage.window.resize_to(*DESKTOP_SIZE)
    sign_in_as(@admin_user)
    visit tenant_integration_path("hris")

    within("#refused-fields") do
      assert_selector "th", text: /first seen/i
      within("tr[data-refused-field='level_field']") { assert_text "1 Dec 2026" }
    end
  end

  should "keep the first seen day off a phone's table" do
    page.driver.browser.manage.window.resize_to(*MOBILE_SIZE)
    sign_in_as(@admin_user)
    visit tenant_integration_path("hris")

    within("#refused-fields") do
      assert_selector "th", text: /last seen/i
      assert_no_selector "th", text: /first seen/i
    end
  end
end
