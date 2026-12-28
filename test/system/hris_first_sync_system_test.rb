# frozen_string_literal: true

require "application_system_test_case"

# An admin whose HRIS sync stopped, or is off, finds out why on the HRIS page.
class HrisFirstSyncSystemTest < ApplicationSystemTestCase
  setup do
    @tenant = FactoryBot.create(:tenant, :with_hibob_config)
    @admin_user = FactoryBot.create(:user)
    ActsAsTenant.with_tenant(@tenant) { FactoryBot.create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin) }
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |viewport, size|
    context "at #{viewport}" do
      setup do
        resize_page_to(*size)
        sign_in_as(@admin_user)
      end

      should "say a refused first sync wrote nothing, and link the runbook" do
        @tenant.note_hris_first_sync_stopped!("refused")

        visit tenant_integration_path("hris")

        within("#first-sync-stopped") do
          assert_text "The first sync wrote nothing"
          assert_text "before adding anyone from HiBob"
          assert_selector "a[href$='#when-the-first-hris-sync-refuses']", text: "Read the runbook"
        end
        assert_no_sideways_overflow
      end

      should "say a first sync stopped waiting, and how to try again" do
        @tenant.note_hris_first_sync_stopped!("waited")

        visit tenant_integration_path("hris")

        within("#first-sync-stopped") do
          assert_text "The first sync stopped waiting"
          assert_text "Press Sync now to try again"
          assert_selector "a[href$='#when-the-first-hris-sync-waits']", text: "Read the runbook"
        end
        assert_no_sideways_overflow
      end

      should "say a first sync failed on an error, without the error, and how to try again" do
        @tenant.note_hris_first_sync_stopped!("failed")

        visit tenant_integration_path("hris")

        within("#first-sync-stopped") do
          assert_text "The first sync failed"
          assert_text "stopped on an error before adding anyone from HiBob"
          assert_text "Press Sync now to try again"
          assert_selector "a[href$='#when-the-first-hris-sync-fails']", text: "Read the runbook"
        end
        assert_no_sideways_overflow
      end

      should "say a first sync's key was refused, and how to fix it" do
        @tenant.note_hris_first_sync_stopped!("key_refused")

        visit tenant_integration_path("hris")

        within("#first-sync-stopped") do
          assert_text "The first sync's key was refused"
          assert_text "HiBob refused the service user id and API token"
          assert_text "save them again below, then press Sync now"
          assert_selector "a[href$='#when-the-first-hris-sync-fails']", text: "Read the runbook"
        end
        assert_no_sideways_overflow
      end

      should "say the sync is off in plain words and disable Sync now while the tenant is not fed" do
        FactoryBot.create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-ada")

        visit tenant_integration_path("hris")

        within("[data-sync-refused]") do
          assert_text "The HRIS sync is off"
          assert_text "Whoever operates this Espalia installation must cut the organisation over"
          assert_no_text "docs/runbooks"
        end
        assert_button "Sync now", disabled: true
        assert_no_sideways_overflow
      end
    end
  end

  should "date the stop in the tenant's time zone" do
    @tenant.update!(time_zone: "Pacific/Auckland")
    travel_to(Time.utc(2026, 12, 2, 20)) { @tenant.note_hris_first_sync_stopped!("refused") }
    sign_in_as(@admin_user)

    visit tenant_integration_path("hris")

    assert_selector "#first-sync-stopped", text: "On 3 Dec 2026"
  end

  should "say nothing once the tenant has synced" do
    @tenant.note_hris_first_sync_stopped!("refused")
    @tenant.hris_config.last_synced_at = Time.current
    @tenant.save!
    sign_in_as(@admin_user)

    visit tenant_integration_path("hris")

    assert_text "HRIS Integration"
    assert_no_selector "#first-sync-stopped"
  end
end
