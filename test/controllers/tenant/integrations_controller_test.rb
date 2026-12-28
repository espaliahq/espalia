# frozen_string_literal: true

require "test_helper"

class Tenant::IntegrationsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @admin_user  = create(:user, password: "password123")
    @member_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)

      @person = create(:person,
        tenant: @tenant,
        name: "Alice Engineer",
        email: "alice@example.com",
        job_title: "Software Engineer",
        hris_source: "hibob",
        status: "active"
      )
    end
  end

  context "as a tenant admin" do
    setup { sign_in @admin_user }

    context "GET /integrations" do
      should "render the integrations index" do
        get tenant_integrations_path

        assert_response :success
        assert_includes response.body, "Integrations"
        assert_includes response.body, "HRIS"
      end

      should "show the Slack connect affordance when configured but not connected" do
        Slack.stub(:configured?, true) do
          get tenant_integrations_path
        end
        assert_includes response.body, "Slack"
        assert_includes response.body, "Connect Slack"
        assert_includes response.body, tenant_slack_install_path
      end

      should "show the connected workspace + disconnect when connected" do
        @tenant.connect_slack!(bot_token: "xoxb-1", team_id: "T1", team_name: "Acme HQ")
        Slack.stub(:configured?, true) do
          get tenant_integrations_path
        end
        assert_includes response.body, "Acme HQ"
        assert_includes response.body, "Disconnect"
      end
    end

    context "GET /integrations/hris" do
      should "render the HRIS detail page" do
        get tenant_integration_path("hris")

        assert_response :success
        assert_includes response.body, "HRIS Integration"
        assert_includes response.body, "Configuration"
        assert_includes response.body, "Role Mappings"
        assert_includes response.body, "Imported People"
        assert_includes response.body, "Alice Engineer"
        assert_includes response.body, "Software Engineer"
      end
    end

    context "GET /integrations/hris with an HRIS level field" do
      should "offer each person's level as a mapping's level" do
        get tenant_integration_path("hris")

        assert_select "#hris-mapping-level option[value='']", text: "From each person’s level"
      end

      should "say each person's level comes from the Org Graph" do
        get tenant_integration_path("hris")

        assert_select "#hris-mapping-level-hint", text: /Each person’s level comes from the Org Graph/
      end
    end

    context "GET /integrations/hris without an HRIS level field" do
      setup do
        @tenant.hris_config.level_field_id = nil
        @tenant.save!
      end

      should "offer only fixed levels, and say what each person's level needs" do
        get tenant_integration_path("hris")

        assert_select "#hris-mapping-level option", text: "From each person’s level", count: 0
        assert_select "#hris-mapping-level-hint",
                      text: /“From each person’s level” needs a level field set on the HRIS connection\. Until one is set, each title needs a fixed level\./
      end
    end

    context "GET /integrations/hris with a title nobody mapped" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          create(:person, tenant: @tenant, name: "Una Mapped", email: "una@example.com",
                 job_title: "Chief Vibes Officer", hris_source: "hibob", status: "active")
        end
      end

      should "list it with a way to map it" do
        get tenant_integration_path("hris")

        assert_select "#unmapped-titles tr[data-unmapped-title='Chief Vibes Officer']" do
          assert_select "button[aria-label='Map Chief Vibes Officer to a role']"
        end
        assert_select "##{Views::Integrations::HrisMappingModal::ID} form[action='#{tenant_hris_title_mapping_path}']"
      end

      should "offer each mapped title as editable and removable" do
        get tenant_integration_path("hris")

        assert_select "[data-mapped-title='Software Engineer']" do
          assert_select "button[aria-label='Edit mapping for Software Engineer']"
          assert_select "button[aria-label='Remove mapping for Software Engineer']"
        end
      end
    end

    context "GET /integrations/hris with a unit the sync left out of a structure" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          @org = build_org_graph(@tenant)
          create(:hris_sync_issue, tenant: @tenant, unit_id: @org[:payments], parent_id: @org[:checkout],
                                   structure_unit_id: @org[:engineering])
        end
      end

      should "list the unit with its HRIS parent and the structure it would enter" do
        get tenant_integration_path("hris")

        assert_select "#sync-issues tr[data-sync-issue='#{@org[:payments]}']" do
          assert_select "td", text: "Payments"
          assert_select "td", text: "Checkout"
          assert_select "td", text: "Engineering"
        end
      end
    end

    should "show no sync issues card while there are none" do
      get tenant_integration_path("hris")

      assert_select "#sync-issues", count: 0
    end

    should "say what the absence brake held, beside the day the sync last ran, and never the people digest" do
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                           people_digest: "f" * 64, today: Date.new(2026, 12, 1))
      end

      get tenant_integration_path("hris")

      assert_select "#leavings-held", text: /7 of 40 employed people would have left at once/
      assert_select "#leavings-held", text: /keeps their access/
      assert_select "dt", text: "Last synced"
      assert_not_includes response.body, "f" * 64
    end

    should "show no held leavings while the brake holds nothing" do
      get tenant_integration_path("hris")

      assert_select "#leavings-held", count: 0
    end

    should "show no held leavings once the HRIS sync is off, as no sync will let them through" do
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40, today: Date.new(2026, 12, 1))
      end
      @tenant.hris_config.sync_enabled = false
      @tenant.save!

      get tenant_integration_path("hris")

      assert_select "#leavings-held", count: 0
    end

    context "GET /integrations/hris while leavings are held" do
      setup do
        @tenant.update!(org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
        @hold = ActsAsTenant.with_tenant(@tenant) do
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                             people_digest: "f" * 64, today: Date.new(2026, 12, 1))
        end
      end

      should "offer a confirmation that spells out what marking them as left takes away, bound to the hold" do
        get tenant_integration_path("hris")

        assert_select "#leavings-held button", text: "Let these leavings through"
        assert_select "#confirm-leavings" do
          assert_select "*", text: /7 people will be marked as left\./
          assert_select "*", text: /They lose sign-in and MCP access, are withdrawn from cycles and unassigned from frameworks, and their team memberships end\./
          assert_select "*", text: /If the HRIS later shows them employed, they come back without their teams\. They rejoin an open cycle only in the framework their job title maps to\./
          assert_select "form[action='#{tenant_hris_leavings_confirmation_path}'][method=post]"
          { hold_id: @hold.id, would_leave: 7, employed: 40, missing: 4, inactive: 3, first_seen_on: "2026-12-01",
            held_version: @hold.held_version }.each do |key, value|
            assert_select "input[type=hidden][name='hris_leavings_confirmation[#{key}]'][value='#{value}']"
          end
          assert_select "button[type=submit]", text: "Mark 7 people as left"
        end
      end

      should "show who confirmed the hold and when, in place of the confirmation" do
        ActsAsTenant.with_tenant(@tenant) do
          ada = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, name: "Ada Admin"))
          travel_to(Time.zone.parse("2026-12-02 10:00")) { HrisLeavingsConfirmation.confirm!(@hold, user_id: ada.user_id) }
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held", text: /Ada Admin confirmed these leavings on 2 Dec 2026\. The next sync marks the 7 people as left if HiBob still shows the same people\./
        assert_select "#confirm-leavings", count: 0
      end

      should "offer the confirmation again, and not name the earlier one, once the hold reads different people" do
        ActsAsTenant.with_tenant(@tenant) do
          HrisLeavingsConfirmation.confirm!(@hold, user_id: create(:tenant_user, tenant: @tenant, role: :admin).user_id)
          HrisSyncIssue.record_leavings_held(provider: "hibob", **@hold.counts.slice(*HrisSyncIssue::HELD_COUNTS).symbolize_keys,
                                             people_digest: "e" * 64)
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held", text: /confirmed these leavings/, count: 0
        assert_select "#leavings-held button", text: "Let these leavings through"
      end

      should "name a platform admin with no membership who confirmed the hold only as a platform admin" do
        platform_admin = create(:user, global_admin: true, email: "pat.platform@example.com")
        ActsAsTenant.with_tenant(@tenant) do
          travel_to(Time.zone.parse("2026-12-02 10:00")) do
            HrisLeavingsConfirmation.confirm!(@hold, user_id: platform_admin.id, as_platform_admin: true)
          end
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held", text: /A platform admin confirmed these leavings on 2 Dec 2026\./
        assert_not_includes response.body, platform_admin.email
      end

      should "say a confirmed sync marked only some of the people as left" do
        ActsAsTenant.with_tenant(@tenant) do
          ada = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, name: "Ada Admin"))
          confirmation, = HrisLeavingsConfirmation.confirm!(@hold, user_id: ada.user_id)
          confirmation.record_attempt!(correlation_id: "run-1")
          travel_to(Time.zone.parse("2026-12-03 10:00")) do
            confirmation.fall_short!(correlation_id: "run-1", counts: @hold.counts.merge("would_leave" => 5, "missing" => 2))
          end
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held p.font-semibold", text: "Some leavings are still held"
        assert_select "#leavings-held", text: /Since \d+ \w+ \d{4}, HRIS syncs have held back leavings:/
        assert_select "#leavings-held", text: /The sync on 3 Dec 2026 marked 5 of the 7 confirmed people as left\./
        assert_select "#leavings-held", text: /Anyone who has really left keeps their access/, count: 0
        assert_equal 1, response.body.scan("weighs the rest again").size
        assert_select "#confirm-leavings", count: 0
      end

      should "offer the confirmation again, without the shortfall, once the next sync records the hold again" do
        ActsAsTenant.with_tenant(@tenant) do
          ada = create(:tenant_user, tenant: @tenant, role: :admin)
          confirmation, = HrisLeavingsConfirmation.confirm!(@hold, user_id: ada.user_id)
          confirmation.record_attempt!(correlation_id: "run-1")
          confirmation.fall_short!(correlation_id: "run-1", counts: @hold.counts.merge("would_leave" => 5, "missing" => 2))
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 2, inactive: 4, employed: 40,
                                             people_digest: "digest-b", today: Date.new(2026, 12, 4))
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held p.font-semibold", text: "Leavings are being held back"
        assert_select "#leavings-held", text: /couldn't write all of them|confirmed (?:person|people) as left/, count: 0
        assert_select "#confirm-leavings button[type=submit]", text: "Mark 6 people as left"
      end

      should "not say an earlier hold's sync fell short under a new hold" do
        ActsAsTenant.with_tenant(@tenant) do
          ada = create(:tenant_user, tenant: @tenant, role: :admin)
          confirmation, = HrisLeavingsConfirmation.confirm!(@hold, user_id: ada.user_id)
          confirmation.record_attempt!(correlation_id: "run-1")
          confirmation.fall_short!(correlation_id: "run-1", counts: @hold.counts.merge("would_leave" => 5, "missing" => 2))
          HrisSyncIssue.clear_leavings_held
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 9, missing: 9, inactive: 0, employed: 40,
                                             people_digest: "digest-b")
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held", text: /couldn't write all of them|confirmed (?:person|people) as left/, count: 0
      end

      should "offer no confirmation for a hold recorded before it could be confirmed" do
        ActsAsTenant.with_tenant(@tenant) do
          HrisSyncIssue.clear_leavings_held
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                             today: Date.new(2026, 12, 1))
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held", text: /This hold was recorded before it could be confirmed\. The next sync records it again, and it can be confirmed then\./
        assert_select "#confirm-leavings", count: 0
      end

      should "offer no confirmation when the HRIS returned nobody, and say to check the connection" do
        ActsAsTenant.with_tenant(@tenant) do
          HrisSyncIssue.clear_leavings_held
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 40, missing: 40, inactive: 0, employed: 40,
                                             returned_nobody: true, today: Date.new(2026, 12, 1))
        end

        get tenant_integration_path("hris")

        assert_select "#leavings-held", text: /Check the HRIS connection; leavings from an empty response can't be let through\./
        assert_select "#confirm-leavings", count: 0
      end

      should "offer no confirmation while the sync is refused, as confirming starts a sync" do
        @tenant.update!(person_development_fed_at: nil)

        get tenant_integration_path("hris")

        assert_select "[data-sync-refused]"
        assert_select "#leavings-held", text: /The HRIS sync is off, so nobody can let these leavings through yet\./
        assert_select "#leavings-held", text: /an admin can let these leavings through once from the HRIS page/, count: 0
        assert_select "#confirm-leavings", count: 0
      end
    end

    context "GET /integrations/unknown" do
      should "redirect to index with alert" do
        get tenant_integration_path("unknown")

        assert_redirected_to tenant_integrations_path
        follow_redirect!
        assert_includes response.body, "Unknown integration"
      end
    end

    context "POST /integrations/hris/sync" do
      should "enqueue HrisSyncJob and redirect with notice" do
        @tenant.update!(org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)

        assert_enqueued_with(job: HrisSyncJob) do
          post sync_tenant_integration_path("hris")
        end

        assert_redirected_to tenant_integration_path("hris")
        follow_redirect!
        assert_includes response.body, "HRIS sync queued"
      end

      should "alert when integration is not configured" do
        @tenant.hris_credentials = nil
        @tenant.save!

        assert_no_enqueued_jobs only: HrisSyncJob do
          post sync_tenant_integration_path("hris")
        end

        assert_redirected_to tenant_integration_path("hris")
        follow_redirect!
        assert_includes response.body, "not fully configured"
      end

      should "refuse in plain words while the Org Graph does not feed Person Development" do
        assert_no_enqueued_jobs only: HrisSyncJob do
          post sync_tenant_integration_path("hris")
        end

        assert_redirected_to tenant_integration_path("hris")
        assert_equal Hris::SyncRefused::NOTICE, flash[:alert]
        assert_not_includes flash[:alert], "docs/runbooks"
      end

      should "queue a tenant's first sync, which cuts it over itself" do
        @person.update_columns(hris_source: nil)

        assert_enqueued_with(job: HrisSyncJob) do
          post sync_tenant_integration_path("hris")
        end
      end
    end

    context "GET /integrations/hris and the refused sync" do
      should "show the notice and disable Sync now while the tenant is not fed" do
        @tenant.update!(org_graph_people_projected_at: Time.current)

        get tenant_integration_path("hris")

        assert_select "[data-sync-refused]", text: /#{Regexp.escape(Hris::SyncRefused::NOTICE)}/
        assert_select "[data-sync-refused]", text: /docs\/runbooks/, count: 0
        assert_select "button[type=submit][disabled]", text: "Sync now"
      end

      should "show no notice and enable Sync now before the tenant's first sync" do
        @person.update_columns(hris_source: nil)

        get tenant_integration_path("hris")

        assert_select "[data-sync-refused]", count: 0
        assert_select "button[type=submit]:not([disabled])", text: "Sync now"
      end

      should "show no notice and enable Sync now once the tenant is fed" do
        @tenant.update!(org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)

        get tenant_integration_path("hris")

        assert_select "[data-sync-refused]", count: 0
        assert_select "button[type=submit]:not([disabled])", text: "Sync now"
      end
    end
  end

  context "as a tenant member" do
    setup { sign_in @member_user }

    should "deny GET /integrations" do
      get tenant_integrations_path
      assert_redirected_to root_path
      follow_redirect!  # / renders the Home dashboard, which shows the flash alert
      assert_includes response.body, "You are not authorized"
    end

    should "deny GET /integrations/hris" do
      get tenant_integration_path("hris")
      assert_redirected_to root_path
    end

    should "offer no confirmation of held leavings, as the HRIS page is refused" do
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                           people_digest: "f" * 64, today: Date.new(2026, 12, 1))
      end

      get tenant_integration_path("hris")
      assert_redirected_to root_path
      follow_redirect!

      assert_select "#leavings-held", count: 0
      assert_select "#confirm-leavings", count: 0
    end

    should "deny POST /integrations/hris/sync and not enqueue the job" do
      assert_no_enqueued_jobs only: HrisSyncJob do
        post sync_tenant_integration_path("hris")
      end
      assert_redirected_to root_path
    end
  end

  context "unauthenticated" do
    should "redirect /integrations to sign in" do
      get tenant_integrations_path
      assert_redirected_to new_user_session_path
    end

    should "redirect POST /integrations/hris/sync to sign in" do
      post sync_tenant_integration_path("hris")
      assert_redirected_to new_user_session_path
    end
  end

  private

  def sign_in(user)
    post user_session_path, params: { user: { email: user.email, password: "password123" } }
  end
end
