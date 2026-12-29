# frozen_string_literal: true

require "application_system_test_case"

# An admin reads what the absence brake held, sees what marking those people
# as left takes away, and lets the leavings through once.
class HrisLeavingsConfirmationSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config,
                                hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                                org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
    @tenant.hris_config.last_synced_at = 1.week.ago
    @tenant.save!
    @admin_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin,
                                      person: FactoryBot.create(:person, tenant: @tenant, name: "Ada Admin"))
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                         people_digest: "e" * 64, today: Date.new(2026, 12, 1))
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    context "at #{viewport}" do
      setup do
        resize_page_to(*size)
        sign_in_as(@admin_user)
      end

      should "spell out what letting the leavings through takes away, then show who confirmed it" do
        visit tenant_integration_path("hris")
        within("#leavings-held") { assert_text "Leavings are being held back" }
        wait_for_stimulus "modal", scope: "#leavings-held"
        click_button_with_js_fallback "Let these leavings through", expect_text: "7 people will be marked as left."

        within("#confirm-leavings") do
          assert_text "7 people will be marked as left."
          assert_text "They lose sign-in and MCP access, are withdrawn from cycles and unassigned from frameworks, " \
                      "and their team memberships end."
          assert_text "If the HRIS later shows them employed, they come back without their teams. " \
                      "They rejoin an open cycle only in the framework their job title maps to."
          assert_no_sideways_overflow
        end
        click_button_with_js_fallback "Mark 7 people as left",
                                      expect_text: "Confirmed. A sync is queued. It marks these 7 people as left if HiBob still shows the same people."
        within("#leavings-held") do
          assert_text(/Ada Admin confirmed these leavings on \d+ \w+ \d{4}\. The next sync marks the 7 people as left if HiBob still shows the same people\./)
          assert_no_button "Let these leavings through"
        end
        assert_no_sideways_overflow
      end

      should "say another service user voids the confirmation, then void it and clear the hold on save" do
        ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.confirm!(HrisSyncIssue.leavings_held, user_id: @admin_user.id) }

        visit tenant_integration_path("hris")
        within("#connection-voids-confirmation") do
          assert_text "The held leavings are confirmed for the next sync. Saving another provider or service user id " \
                      "voids that confirmation, and you confirm again after the next sync. A new API token keeps it."
        end
        assert_no_sideways_overflow

        fill_in "Service user id", with: "svc-new"
        click_button_with_js_fallback "Save connection", expect_text: "HRIS connection saved."
        assert_no_selector "#leavings-held"
        assert_no_selector "#connection-voids-confirmation"
        ActsAsTenant.with_tenant(@tenant) do
          assert_equal [ "voided" ], HrisLeavingsConfirmation.where(tenant: @tenant).pluck(:outcome)
        end
      end

      should "say a confirmed sync marked only some of the people as left, and offer no confirmation until the next sync" do
        ActsAsTenant.with_tenant(@tenant) do
          hold = HrisSyncIssue.leavings_held
          confirmation, = HrisLeavingsConfirmation.confirm!(hold, user_id: @admin_user.id)
          confirmation.record_attempt!(correlation_id: "run-1")
          travel_to(Time.zone.parse("2026-12-03 10:00")) do
            confirmation.fall_short!(correlation_id: "run-1", counts: hold.counts.merge("would_leave" => 5, "missing" => 2))
          end
        end

        visit tenant_integration_path("hris")

        within("#leavings-held") do
          assert_text "Some leavings are still held"
          assert_text(/Since \d+ \w+ \d{4}, HRIS syncs have held back leavings:/)
          assert_text "A sync let them through and couldn't write all of them."
          assert_text "The sync on 3 Dec 2026 marked 5 of the 7 confirmed people as left."
          assert_text "The next sync weighs the rest again, and they can be confirmed then."
          assert_no_text "Anyone who has really left keeps their access"
          assert_no_button "Let these leavings through"
        end
        assert_no_selector "#connection-voids-confirmation"
        assert_no_sideways_overflow
      end
    end
  end
end
