# frozen_string_literal: true

require "application_system_test_case"

# The held-leavings notice names, for an admin, the people whose leaving the
# last sync let through and couldn't write.
class HrisUnwrittenLeavingsSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config,
                                hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                                org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
    @tenant.hris_config.last_synced_at = 1.week.ago
    @tenant.save!
    @admin_user = FactoryBot.create(:user)
    @member_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
      @people = [ "Pat Example", "Sam Example" ].map { FactoryBot.create(:person, tenant: @tenant, name: it, email: "#{it.split.first.downcase}@example.com") }
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                         people_digest: "e" * 64, today: Date.new(2026, 12, 1))
      HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: @people.map(&:id), as_seen: HrisSyncIssue.leavings_held_seen)
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    should "name, beside the notice, each person whose leaving a sync couldn't write, at #{viewport}" do
      resize_page_to(*size)
      sign_in_as(@admin_user)

      visit tenant_integration_path("hris")

      within("#leavings-held") do
        assert_text "A sync couldn't mark 2 people as left, so this notice stays until a sync does. " \
                    "This list is apart from the leavings a confirmation lets through:"
        @people.each do |person|
          within("li[data-unwritten-leaving='#{person.id}']") { assert_text person.name }
        end
        assert_no_text "pat@example.com"
      end
      assert_no_sideways_overflow
    end
  end

  should "show a member none of it" do
    sign_in_as(@member_user)

    visit tenant_integration_path("hris")

    assert_no_selector "#leavings-held"
    assert_no_text "Pat Example"
  end
end
