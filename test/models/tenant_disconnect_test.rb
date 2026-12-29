# frozen_string_literal: true

require "test_helper"

class TenantDisconnectTest < ActiveSupport::TestCase
  context "#disconnect_hris!" do
    should "drop the credentials and stop the sync, keeping the config" do
      tenant = create(:tenant, :with_hibob_config)

      tenant.disconnect_hris!

      tenant.reload
      assert_nil tenant.hris_credentials
      assert_not tenant.hris_secrets.complete?
      assert_not tenant.hris_config.sync_enabled?
      assert_equal "hibob", tenant.hris_config.provider, "the config survives for a reconnect"
      assert_not_empty tenant.hris_config.role_mappings
      assert_not tenant.hris_config.configured?(tenant)
    end

    should "leave the people the HRIS supplied as they are, marking nobody left" do
      tenant = create(:tenant, :with_hibob_config)
      person = ActsAsTenant.with_tenant(tenant) { create(:person, tenant:, external_id: "bob-1", hris_source: "hibob") }
      before = person.reload.attributes
      events = -> { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).count }
      written = ActsAsTenant.with_tenant(tenant) { events.() }

      tenant.disconnect_hris!

      assert_equal before, person.reload.attributes
      assert_equal written, ActsAsTenant.with_tenant(tenant) { events.() }
    end

    should "clear the leaving dates the HRIS sent" do
      tenant = create(:tenant, :with_hibob_config)
      ActsAsTenant.with_tenant(tenant) do
        HrisSyncIssue.record_leaving_date_held(person_id: create(:person, tenant:).id, provider: "hibob",
                                               hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1))
      end

      tenant.disconnect_hris!

      assert_empty HrisSyncIssue.unscoped.where(tenant:)
    end

    should "clear the leaving dates the HRIS sent when another account takes over, and keep them for the same one" do
      tenant = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      held = -> { HrisSyncIssue.unscoped.where(tenant:, kind: "leaving_date_held").count }
      ActsAsTenant.with_tenant(tenant) do
        HrisSyncIssue.record_leaving_date_held(person_id: create(:person, tenant:).id, provider: "hibob",
                                               hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1))
      end

      tenant.update_hris!(settings: { sync_enabled: false })
      assert_equal 1, held.()

      tenant.update_hris!(service_user_id: "svc-2", api_token: "tok-other")
      assert_equal 0, held.()
    end

    should "drop the parents the HRIS sync read when another account is saved or the HRIS is disconnected, and keep them otherwise" do
      tenant = create(:tenant)
      other = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      read_parent = ->(at) { HrisUnitParentProposal.create!(tenant: at, unit_id: SecureRandom.uuid_v7, parent_id: SecureRandom.uuid_v7, first_seen_on: Date.current) }
      held = -> { HrisUnitParentProposal.unscoped.where(tenant:).count }
      ActsAsTenant.with_tenant(other) { read_parent.(other) }
      ActsAsTenant.with_tenant(tenant) { read_parent.(tenant) }

      tenant.update_hris!(settings: { sync_enabled: false, role_mappings: [] })
      assert_equal 1, held.()

      tenant.update_hris!(api_token: "tok-rotated")
      assert_equal 1, held.()

      tenant.update_hris!(service_user_id: "svc-2", api_token: "tok-other")
      assert_equal 0, held.()

      ActsAsTenant.with_tenant(tenant) { read_parent.(tenant) }
      tenant.disconnect_hris!
      assert_equal 0, held.()
      assert_equal 1, HrisUnitParentProposal.unscoped.where(tenant: other).count
    end

    should "clear the held leavings, voiding a pending confirmation, when the sync is turned off or back on" do
      tenant = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      hold = -> { ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.leavings_held } }
      record = lambda do
        ActsAsTenant.with_tenant(tenant) do
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
          create(:hris_leavings_confirmation, hold_id: hold.().id, provider: "hibob", counts: hold.().counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                              people_digest: "d", hold_first_seen_on: hold.().first_seen_on)
        end
      end

      record.()
      tenant.update_hris!(settings: { sync_enabled: false })
      assert_nil hold.()
      assert_equal "voided", HrisLeavingsConfirmation.unscoped.where(tenant:).sole.outcome

      ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10) }
      tenant.update_hris!(settings: { sync_enabled: true })
      assert_nil hold.()
    end

    should "clear everything held, voiding a pending confirmation, when the tenant changes provider" do
      tenant = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      tenant.update_columns(hris_config: tenant.hris_config.attributes.merge("provider" => "an_earlier_hris"))
      ActsAsTenant.with_tenant(tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
        hold = HrisSyncIssue.leavings_held
        create(:hris_leavings_confirmation, hold_id: hold.id, provider: "hibob", counts: hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                            people_digest: "d", hold_first_seen_on: hold.first_seen_on)
        HrisSyncIssue.record_leaving_date_held(person_id: create(:person, tenant:).id, provider: "hibob",
                                               hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1))
        HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ create(:person, tenant:).id ],
                                                as_seen: HrisSyncIssue.leavings_held_seen)
      end

      tenant.reload.update_hris!(settings: { provider: "hibob" })

      assert_equal "hibob", tenant.reload.hris_config.provider
      assert_empty HrisSyncIssue.unscoped.where(tenant:, kind: %w[leavings_held leaving_date_held leaving_unwritten])
      assert_equal "voided", HrisLeavingsConfirmation.unscoped.where(tenant:).sole.outcome
    end

    should "keep every held issue for a new API token, and clear them all for another service user" do
      tenant = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      kinds = %w[leavings_held leaving_date_held leaving_unwritten]
      held = -> { HrisSyncIssue.unscoped.where(tenant:, kind: kinds).pluck(:kind).sort }
      ActsAsTenant.with_tenant(tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
        HrisSyncIssue.record_leaving_date_held(person_id: create(:person, tenant:).id, provider: "hibob",
                                               hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1))
        HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ create(:person, tenant:).id ],
                                                as_seen: HrisSyncIssue.leavings_held_seen)
      end

      tenant.update_hris!(api_token: "tok-rotated")
      assert_equal kinds.sort, held.()

      tenant.update_hris!(service_user_id: "svc-2")
      assert_empty held.()
    end

    should "void a pending confirmation on a disconnect, and leave it void when the same service user reconnects" do
      tenant = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      ActsAsTenant.with_tenant(tenant) do
        hold = HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
        create(:hris_leavings_confirmation, hold_id: hold.id, provider: "hibob", counts: hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                            people_digest: "d", hold_first_seen_on: hold.first_seen_on)
      end

      tenant.disconnect_hris!
      tenant.reload.update_hris!(settings: { sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-fresh")

      assert_equal "voided", HrisLeavingsConfirmation.unscoped.where(tenant:).sole.outcome
      assert_nil ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.leavings_held }
    end

    should "keep the held leavings for a save that changes neither the account nor the sync switch" do
      tenant = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10) }

      tenant.update_hris!(settings: { sync_enabled: true }, service_user_id: "svc-1")

      assert ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.leavings_held }
    end

    should "move the settings generation on for exactly the saves that clear the held leavings" do
      tenant = create(:tenant)
      tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      saves = { "the same account and switch" => -> { tenant.update_hris!(settings: { sync_enabled: true }, service_user_id: "svc-1") },
                "the sync turned off" => -> { tenant.update_hris!(settings: { sync_enabled: false }) },
                "the sync turned back on" => -> { tenant.update_hris!(settings: { sync_enabled: true }) },
                "a new API token" => -> { tenant.update_hris!(api_token: "tok-other") },
                "another service user" => -> { tenant.update_hris!(service_user_id: "svc-2") },
                "a disconnect" => -> { tenant.disconnect_hris! } }

      saves.each do |save, run|
        ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10) }
        before = tenant.reload.hris_settings_generation

        run.()

        cleared = ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.leavings_held }.nil?
        assert_equal cleared, tenant.reload.hris_settings_generation == before + 1, save
      end
    end

    should "save, and sever, on an instance a refused save left with the generation moved on" do
      tenant = create(:tenant, :with_hibob_config)
      assert_raises(ActiveRecord::RecordInvalid) { tenant.update_hris!(settings: { provider: "nope" }, service_user_id: "svc-other") }

      tenant.update_hris!(service_user_id: "svc-other")
      assert_equal 1, tenant.reload.hris_settings_generation

      assert_raises(ActiveRecord::RecordInvalid) { tenant.update_hris!(settings: { provider: "nope" }, service_user_id: "svc-third") }
      tenant.disconnect_hris!
      assert_equal 2, tenant.reload.hris_settings_generation
    end

    should "sever even when the stored config no longer validates" do
      tenant = create(:tenant, :with_hibob_config)
      tenant.update_columns(hris_config: HrisConfig.new(provider: "bamboohr", sync_enabled: true))

      tenant.disconnect_hris!

      tenant.reload
      assert_nil tenant.hris_credentials
      assert_not tenant.hris_config.sync_enabled?
    end

    should "keep sync state a job wrote since this tenant was loaded" do
      tenant = create(:tenant, :with_hibob_config)
      stale = Tenant.find(tenant.id)
      tenant.with_lock do
        tenant.hris_config.last_synced_at = Time.zone.parse("2026-11-01 10:00")
        tenant.save!
      end

      stale.disconnect_hris!

      assert_equal Time.zone.parse("2026-11-01 10:00"), stale.reload.hris_config.last_synced_at
    end
  end

  context "#remove_ai_api_key!" do
    should "drop the key and switch suggestions off, keeping the model settings" do
      tenant = create(:tenant, :with_ai_model)
      tenant.update_ai_model!(settings: { suggestions_enabled: true })

      tenant.remove_ai_api_key!

      tenant.reload
      assert_nil tenant.ai_credentials
      assert_not tenant.ai_secrets.api_key?
      assert_not tenant.ai_config.suggestions_enabled?
      assert_equal "anthropic", tenant.ai_config.provider, "the settings survive"
      assert_raises(ActiveRecord::RecordInvalid, "suggestions cannot come back without a key") do
        tenant.update_ai_model!(settings: { suggestions_enabled: true })
      end
    end

    should "clear the legacy settings switch too" do
      tenant = create(:tenant, :with_ai_model, settings: { "evidence_suggestions_enabled" => true })

      tenant.remove_ai_api_key!

      assert_not tenant.reload.evidence_suggestions_enabled?
    end

    should "work on an instance left dirty by a refused save" do
      tenant = create(:tenant, :with_ai_model)
      assert_raises(ActiveRecord::RecordInvalid) do
        tenant.update_ai_model!(settings: { provider: "openai_compatible", base_url: "https://other.example.com/v1", model: "a/b" })
      end

      tenant.remove_ai_api_key!

      assert_not tenant.reload.ai_secrets.api_key?
    end
  end

  context "#disconnect_feedback_exchange!" do
    should "drop both secrets and the key ids, disable the exchange, keep the peer" do
      tenant = create(:tenant)
      tenant.update_feedback_exchange!(
        settings: { provider: "exchange", peer_name: "chip", base_url: "https://chip.example.com/api/feedback-exchange", enabled: true },
        outbound_secret: "out-secret-0123456789abcdef0123456789abcd",
        inbound_secret: "in-secret-0123456789abcdef0123456789abcd"
      )
      assert tenant.reload.inbound_key_id.present?

      tenant.disconnect_feedback_exchange!

      tenant.reload
      assert_nil tenant.feedback_exchange_credentials
      assert_not tenant.feedback_exchange_secrets.complete?
      assert_nil tenant.inbound_key_id
      assert_nil tenant.previous_inbound_key_id
      assert_not tenant.feedback_exchange_config.enabled?
      assert_equal "chip", tenant.feedback_exchange_config.peer_name, "the peer survives for a reconnect"
    end
  end
end
