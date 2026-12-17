# frozen_string_literal: true

require "test_helper"

class Tenant::HrisLeavingsConfirmationsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant, :with_hibob_config, hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                              org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
    @tenant.hris_config.last_synced_at = 1.week.ago
    @tenant.save!
    @admin_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin,
                                    person: create(:person, tenant: @tenant, name: "Ada Admin"))
      @hold = HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                                 people_digest: "e" * 64, today: Date.new(2026, 12, 1))
    end
  end

  def confirm(without: nil, **overrides)
    post tenant_hris_leavings_confirmation_path, params: {
      hris_leavings_confirmation: { hold_id: @hold.id, would_leave: "7", employed: "40", missing: "4", inactive: "3",
                                    first_seen_on: "2026-12-01", held_version: @hold.held_version }.merge(overrides).except(without)
    }
  end

  def assert_changed
    assert_redirected_to tenant_integration_path("hris")
    assert_equal "Nothing was confirmed: The hold has changed since you read it: read it again and confirm what it now shows.",
                 flash[:alert]
    assert_empty confirmations
    assert_no_enqueued_jobs only: HrisSyncJob
  end

  def hold_again(people_digest:, on:, tenant: @tenant)
    ActsAsTenant.with_tenant(tenant) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                         people_digest:, today: on)
    end
  end

  def confirmations = ActsAsTenant.without_tenant { HrisLeavingsConfirmation.where(tenant: @tenant).to_a }

  should "let an admin confirm the hold, queue a sync and say what it will do" do
    sign_in @admin_user

    assert_enqueued_with(job: HrisSyncJob) { confirm }

    assert_redirected_to tenant_integration_path("hris")
    assert_response :see_other
    assert_equal "Confirmed. A sync is queued. It marks these 7 people as left if HiBob still shows the same people.",
                 flash[:notice]
    assert_equal [ @admin_user.id ], confirmations.map(&:confirmed_by_user_id)
  end

  should "say a repeat confirmation queued no sync" do
    sign_in @admin_user
    confirm
    clear_enqueued_jobs

    confirm

    assert_equal "#{Operations::Integrations::ConfirmHrisLeavings::ALREADY_CONFIRMED}.", flash[:notice]
    assert_no_enqueued_jobs only: HrisSyncJob
    assert_equal 1, confirmations.size
  end

  should "let a global admin who holds a member's membership confirm, naming them as the confirmer" do
    user = create(:user, password: "password123", global_admin: true, global_admin_source: "console")
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user:, role: :member, person: create(:person, tenant: @tenant, name: "Pat Platform"))
    end
    sign_in user

    confirm

    assert_redirected_to tenant_integration_path("hris")
    ActsAsTenant.with_tenant(@tenant) do
      assert_equal({ id: user.id, name: "Pat Platform" }, HrisLeavingsConfirmation.pending_one.confirmed_by)
    end
  end

  should "refuse the confirmation while an admin views as a member, as every write is then refused" do
    member = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member) }
    sign_in @admin_user
    post impersonation_path, params: { tenant_user_id: member.id }

    assert_no_enqueued_jobs(only: HrisSyncJob) { confirm }

    assert_match(/that action is read-only/, flash[:alert])
    assert_empty confirmations
  end

  should "refuse an Org Graph editor who isn't an admin" do
    editor = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: editor, role: :member, org_graph_editor: true)
    end
    sign_in editor

    assert_no_enqueued_jobs(only: HrisSyncJob) { confirm }

    assert_equal "You are not authorized to perform this action.", flash[:alert]
    assert_empty confirmations
  end

  should "refuse a member" do
    member = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: member, role: :member) }
    sign_in member

    assert_no_enqueued_jobs(only: HrisSyncJob) { confirm }

    assert_equal "You are not authorized to perform this action.", flash[:alert]
    assert_empty confirmations
  end

  should "refuse an admin whose membership is no longer admitted, as their person has left" do
    ActsAsTenant.with_tenant(@tenant) { @admin.person.update!(status: "inactive") }
    sign_in @admin_user

    assert_no_enqueued_jobs(only: HrisSyncJob) { confirm }

    assert_nil flash[:notice]
    assert_empty confirmations
  end

  should "refuse counts that are not the hold's, and say why" do
    sign_in @admin_user

    confirm(missing: "3", inactive: "4")

    assert_redirected_to tenant_integration_path("hris")
    assert_response :see_other
    assert_equal "Nothing was confirmed: #{Operations::Integrations::ConfirmHrisLeavings::CHANGED}.", flash[:alert]
    assert_empty confirmations
  end

  should "refuse the same counts over another set of people, recorded since the page was read" do
    sign_in @admin_user
    read = @hold.held_version
    hold_again(people_digest: "f" * 64, on: Date.new(2026, 12, 2))

    confirm(held_version: read)

    assert_changed
  end

  should "accept the page's version after a later sync records the same people again" do
    sign_in @admin_user
    read = @hold.held_version
    hold_again(people_digest: "e" * 64, on: Date.new(2026, 12, 3))

    assert_enqueued_with(job: HrisSyncJob) { confirm(held_version: read) }

    assert_equal 1, confirmations.size
  end

  should "refuse the version of another tenant's hold over the same people and counts" do
    sign_in @admin_user
    elsewhere = hold_again(people_digest: "e" * 64, on: Date.new(2026, 12, 1), tenant: create(:tenant))

    confirm(held_version: elsewhere.held_version)

    assert_changed
  end

  should "refuse a form with no version, or a blank one" do
    sign_in @admin_user

    confirm(without: :held_version)
    assert_changed

    confirm(held_version: "")
    assert_changed
  end

  should "refuse a form with a count missing, rather than read it as zero" do
    sign_in @admin_user

    confirm(inactive: "")

    assert_match(/\ANothing was confirmed: /, flash[:alert])
    assert_empty confirmations
  end
end
