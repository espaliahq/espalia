# frozen_string_literal: true

require "application_system_test_case"

# A return the HRIS dates before the leaving the Org Graph holds is listed for
# admins on the HRIS page, with both dates, and for no one else.
class HrisHeldReturnsSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config)
    @admin_user = FactoryBot.create(:user)
    @member_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
      @person = FactoryBot.create(:person, tenant: @tenant, name: "Pat Example", email: "pat@example.com")
      [ Date.new(2026, 11, 5), Date.new(2026, 11, 8) ].each do |today|
        HrisSyncIssue.record_return_held(person_id: @person.id, provider: "hibob", hris_returned_on: today,
                                         held_left_on: Date.new(2026, 11, 20), today:)
      end
    end
  end

  { "desktop" => [ DESKTOP_SIZE, true ], "mobile" => [ MOBILE_SIZE, false ] }.each do |viewport, (size, seen_shown)|
    should "list the person with the HRIS's return and the leaving the Org Graph holds, #{seen_shown ? 'with' : 'without'} the days seen, at #{viewport}" do
      resize_page_to(*size)
      sign_in_as(@admin_user)

      visit tenant_integration_path("hris")

      within("#held-returns") do
        assert_text "Returns held"
        assert_text "so the Org Graph keeps them left"
        assert_text "Record their return or correct their leaving on their page."
        within("tr[data-held-return='#{@person.id}']") do
          assert_text "Pat Example"
          assert_text "8 Nov 2026"
          assert_text "20 Nov 2026"
          seen_shown ? assert_text("5 Nov 2026") : assert_no_text("5 Nov 2026")
        end
        [ /first seen/i, /last seen/i ].each { seen_shown ? assert_text(it) : assert_no_text(it) }
        assert_no_text "pat@example.com"
      end
      assert_no_sideways_overflow
    end
  end

  should "show a member none of it" do
    sign_in_as(@member_user)

    visit tenant_integration_path("hris")

    assert_no_text "Returns held"
    assert_no_text "Pat Example"
  end
end
