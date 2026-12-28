# frozen_string_literal: true

require "application_system_test_case"

# A leaving the HRIS dates before the person's latest return, or the start
# that followed it, is listed for
# admins on the HRIS page, with both dates, and for no one else.
class HrisHeldLeavingsSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config)
    @admin_user = FactoryBot.create(:user)
    @member_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
      @person = FactoryBot.create(:person, tenant: @tenant, name: "Pat Example", email: "pat@example.com")
      [ Date.new(2026, 11, 2), Date.new(2026, 11, 9) ].each do |today|
        HrisSyncIssue.record_leaving_date_held(person_id: @person.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                               held_left_on: Date.new(2026, 11, 1), today:)
      end
    end
  end

  { "desktop" => [ DESKTOP_SIZE, true ], "mobile" => [ MOBILE_SIZE, false ] }.each do |viewport, (size, seen_shown)|
    should "list the person with the HRIS's date and the one the Org Graph holds, #{seen_shown ? 'with' : 'without'} the days seen, at #{viewport}" do
      resize_page_to(*size)
      sign_in_as(@admin_user)

      visit tenant_integration_path("hris")

      within("#held-leavings") do
        assert_text "Leaving dates held"
        assert_text "before their latest return or the start that followed it"
        assert_text "Their retention period counts from the Org Graph's date."
        assert_text "Each row clears once a sync no longer holds the HRIS's date back."
        within("tr[data-held-leaving='#{@person.id}']") do
          assert_text "Pat Example"
          assert_text "15 Aug 2026"
          assert_text "1 Nov 2026"
          [ "2 Nov 2026", "9 Nov 2026" ].each { seen_shown ? assert_text(it) : assert_no_text(it) }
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

    assert_no_text "Leaving dates held"
    assert_no_text "Pat Example"
  end
end
