# frozen_string_literal: true

require "application_system_test_case"

# Once the HRIS is disconnected, the people it supplied stay as they are and
# the HRIS page lists them for an admin to review (#1203), saying which facts
# the HRIS still supplies and where to hand them back.
class HrisPeopleToReviewSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config, hris_credentials: { "service_user_id" => "u", "api_token" => "t" })
    @admin_user = FactoryBot.create(:user)
    @member_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
      @pat = FactoryBot.create(:person, tenant: @tenant, name: "Pat Example", email: "pat@example.com", external_id: "bob-1", hris_source: "hibob")
      @sam = FactoryBot.create(:person, tenant: @tenant, name: "Sam Sample", external_id: "bob-2", hris_source: "hibob")
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .set_fact_provider("employment_status", "hibob", effective_on: Date.current)
    end
  end

  should "list the people HiBob supplied once an admin disconnects it, and link to where its facts are handed back" do
    sign_in_as(@admin_user)
    visit tenant_integration_path("hris")
    assert_text "Connection settings"
    assert_no_text "People from HiBob to review"

    click_button_with_js_fallback "Disconnect\u2026", expect_text: "nobody is marked as left"
    click_button_with_js_fallback "Disconnect HRIS", expect_text: "HRIS disconnected."

    within("#people-to-review-hibob") do
      assert_text "People from HiBob to review"
      assert_text "HiBob is no longer connected, so it no longer updates these 2 people, and nobody was marked as left."
      assert_text "HiBob still supplies their employment status, and any team place it gave them. A change to those " \
                  "by hand, a leaving or a move out of such a team included, is refused until you hand the fact, or " \
                  "the team's level, back to Espalia in Org Graph settings."
      assert_equal [ "Pat Example", "Sam Sample" ], all("li[data-person-to-review]").map(&:text)
      assert_no_text "pat@example.com"
      click_link "Org Graph settings"
    end
    assert_selector "#org-graph-sources"
  end

  should "not say a leaving is refused while HiBob supplies only their title" do
    ActsAsTenant.with_tenant(@tenant) do
      handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.set_fact_provider("employment_status", "espalia", effective_on: Date.current)
      handler.set_fact_provider("title", "hibob", effective_on: Date.current)
    end
    @tenant.disconnect_hris!
    sign_in_as(@admin_user)

    visit tenant_integration_path("hris")

    within("#people-to-review-hibob") do
      assert_text "HiBob still supplies their title, and any team place it gave them. A change to those by hand, " \
                  "a move out of such a team included, is refused"
      assert_no_text "a leaving"
    end
  end

  should "name the first people and count the rest" do
    @tenant.disconnect_hris!
    shown = Views::Integrations::HrisView::PEOPLE_TO_REVIEW_SHOWN
    ActsAsTenant.with_tenant(@tenant) do
      (shown - 1).times { FactoryBot.create(:person, tenant: @tenant, name: format("Zed %03d", it), external_id: "bob-z#{it}", hris_source: "hibob") }
    end
    sign_in_as(@admin_user)

    visit tenant_integration_path("hris")

    within("#people-to-review-hibob") do
      assert_selector "li[data-person-to-review]", count: shown
      assert_no_link "Zed #{format('%03d', shown - 2)}"
      assert_text "And 1 more person."
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    should "fit the card at #{viewport}" do
      @tenant.disconnect_hris!
      resize_page_to(*size)
      sign_in_as(@admin_user)

      visit tenant_integration_path("hris")

      within("#people-to-review-hibob") do
        assert_link "Pat Example"
        assert_link "Sam Sample"
      end
      assert_no_sideways_overflow
    end
  end

  should "show a member none of it" do
    @tenant.disconnect_hris!
    sign_in_as(@member_user)

    visit tenant_integration_path("hris")

    assert_no_text "People from HiBob to review"
    assert_no_text "Pat Example"
  end
end
