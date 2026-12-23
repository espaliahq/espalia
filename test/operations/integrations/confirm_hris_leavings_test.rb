# frozen_string_literal: true

require "test_helper"

class Operations::Integrations::ConfirmHrisLeavingsTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  DIGEST = "e" * 64

  setup do
    @tenant = create(:tenant, :with_hibob_config, hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                              org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
    @tenant.hris_config.last_synced_at = 1.week.ago
    @tenant.save!
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, name: "Ada Admin"))
      @member = create(:tenant_user, tenant: @tenant, role: :member)
      @hold = HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                                 people_digest: DIGEST, today: Date.new(2026, 12, 1))
    end
  end

  def call(tenant_user: @admin, user: tenant_user&.user, without: nil, **params)
    ActsAsTenant.with_tenant(@tenant) do
      Operations::Integrations::ConfirmHrisLeavings.call(
        context: AuthorizationContext.new(user:, tenant_user:, person: tenant_user&.person),
        params: { hold_id: @hold.id, confirm_would_leave: 7, confirm_employed: 40, confirm_missing: 4, confirm_inactive: 3,
                  confirm_first_seen_on: "2026-12-01", confirm_held_version: @hold.held_version }.merge(params).except(without)
      )
    end
  end

  def confirmations = ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.order(:created_at).to_a }

  def assert_refused(message, &)
    error = assert_raises(Operations::Base::ParameterError, &)
    assert_equal message, error.message
    assert_empty confirmations
    assert_no_enqueued_jobs only: HrisSyncJob
  end

  should "give the confirmation time in UTC whatever the zone the request runs in" do
    freeze_time do
      result = Time.use_zone("Australia/Sydney") { call }

      assert_equal Time.current.utc.iso8601, result[:confirmation][:confirmed_at]
      assert result[:confirmation][:confirmed_at].end_with?("Z")
    end
  end

  should "be a destructive change an admin approves in the app" do
    assert_equal :destructive, Operations::Integrations::ConfirmHrisLeavings.category
    assert_equal :in_app, Operations::Integrations::ConfirmHrisLeavings.approval
  end

  should "record the admin's word on exactly the hold they read, and queue a sync" do
    freeze_time do
      result = nil
      assert_enqueued_with(job: HrisSyncJob, args: [ @tenant ]) { result = call }

      confirmation = confirmations.sole
      assert_equal [ "pending", @hold.id, "hibob", DIGEST, Date.new(2026, 12, 1), @admin.user_id ],
                   [ confirmation.outcome, confirmation.hold_id, confirmation.provider, confirmation.people_digest,
                     confirmation.hold_first_seen_on, confirmation.confirmed_by_user_id ]
      assert_equal({ "would_leave" => 7, "missing" => 4, "inactive" => 3, "employed" => 40 }, confirmation.counts)
      assert_equal({ confirmation: { id: confirmation.id, confirmed_at: Time.current.utc.iso8601,
                                     confirmed_by: { id: @admin.user_id, name: "Ada Admin" } },
                     sync: "queued" }, result)
      assert_not_includes result.to_json, DIGEST
    end
  end

  should "keep the confirmation, and log an error naming the tenant, when the queue refuses the sync" do
    logged = []
    result = HrisSyncJob.stub(:perform_later, false) do
      Rails.logger.stub(:error, ->(message) { logged << message }) { call }
    end

    assert_equal [ "pending" ], confirmations.pluck(:outcome)
    assert_equal "queued", result[:sync]
    assert_equal 1, logged.size
    assert_includes logged.sole, @tenant.id
    assert_includes logged.sole, "was not queued"
  end

  should "answer a repeat on the same hold with the confirmation it already holds, writing nothing twice" do
    first = call
    clear_enqueued_jobs

    repeat = call
    assert_equal first[:confirmation], repeat[:confirmation]
    assert_equal "already_confirmed", repeat[:sync]
    assert_equal Operations::Integrations::ConfirmHrisLeavings::ALREADY_CONFIRMED, repeat[:message]
    assert_equal 1, confirmations.size
    assert_no_enqueued_jobs only: HrisSyncJob
  end

  should "refuse a member" do
    assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: @member) }
    assert_empty confirmations
  end

  should "refuse an Org Graph editor who isn't an admin" do
    editor = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true) }

    assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: editor) }
    assert_empty confirmations
  end

  should "let a global admin who holds a member's membership here confirm, naming them as the confirmer" do
    user = create(:user, global_admin: true)
    membership = ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user:, role: :member, person: create(:person, tenant: @tenant, name: "Pat Platform"))
    end

    result = call(tenant_user: membership)

    assert_equal({ id: user.id, name: "Pat Platform" }, result[:confirmation][:confirmed_by])
    assert_equal user.id, confirmations.sole.confirmed_by_user_id
  end

  should "let a platform admin with no membership confirm, keeping their id and naming them only as a platform admin" do
    user = create(:user, global_admin: true, email: "pat.platform@example.com")

    result = call(tenant_user: nil, user:)

    confirmation = confirmations.sole
    assert_equal [ user.id, true ], [ confirmation.confirmed_by_user_id, confirmation.confirmed_as_platform_admin ]
    assert_equal({ id: user.id, name: "A platform admin" }, result[:confirmation][:confirmed_by])
    assert_not_includes result.to_json, user.email
  end

  should "refuse a platform admin who has lost the platform role since the session began" do
    user = create(:user, global_admin: true)
    User.where(id: user.id).update_all(global_admin: false)

    assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: nil, user:) }
    assert_empty confirmations
  end

  should "refuse a platform admin whose account has been removed since the session began" do
    user = create(:user, global_admin: true)
    User.find(user.id).destroy!

    assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: nil, user:) }
    assert_empty confirmations
  end

  should "check the confirmer again under the hold's lock, refusing one who lost the right while it waited" do
    real = IntegrationsPolicy.method(:hris_leavings_confirmer)
    log = []
    lose_it_under_the_lock = lambda do |context|
      log << :check
      real.call(context) unless log.count(:check) > 1
    end
    hold_locks = ->(*, payload) { log << :hold_locked if payload[:sql].match?(/FROM "hris_sync_issues".*FOR UPDATE/m) }
    user = create(:user, global_admin: true)

    ActiveSupport::Notifications.subscribed(hold_locks, "sql.active_record") do
      IntegrationsPolicy.stub(:hris_leavings_confirmer, lose_it_under_the_lock) do
        assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: nil, user:) }
      end
    end
    assert_equal %i[check hold_locked check], log
    assert_empty confirmations
  end

  should "refuse an admin whose person has left, as their membership is no longer admitted" do
    ActsAsTenant.with_tenant(@tenant) { @admin.person.update!(status: "inactive") }

    assert_raises(Pundit::NotAuthorizedError) { call }
    assert_empty confirmations
  end

  should "refuse counts that are not the hold's" do
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(confirm_would_leave: 8) }
  end

  should "refuse a split of missing and inactive that is not the hold's, even with the same totals" do
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(confirm_missing: 3, confirm_inactive: 4) }
  end

  should "refuse a first day that is not the hold's" do
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(confirm_first_seen_on: "2026-11-30") }
  end

  should "refuse a hold id that is not the hold's" do
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(hold_id: SecureRandom.uuid_v7) }
  end

  should "refuse the same counts over another set of people, recorded since the admin read the hold" do
    read = @hold.held_version
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                         people_digest: "f" * 64, today: Date.new(2026, 12, 2))
    end

    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(confirm_held_version: read) }
  end

  should "accept the version the admin read after a later sync records the same people again" do
    read = @hold.held_version
    again = ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                         people_digest: DIGEST, today: Date.new(2026, 12, 3))
    end

    assert_equal [ @hold.id, Date.new(2026, 12, 3), read ], [ again.id, again.last_seen_on, again.held_version ]
    assert_equal "queued", call(confirm_held_version: read)[:sync]
  end

  should "refuse the version of another tenant's hold over the same people and counts" do
    other = create(:tenant)
    elsewhere = ActsAsTenant.with_tenant(other) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                         people_digest: DIGEST, today: Date.new(2026, 12, 1))
    end

    assert_not_equal @hold.held_version, elsewhere.held_version
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(confirm_held_version: elsewhere.held_version) }
  end

  should "refuse a call with no version, or a blank one, in the words a wrong version gets" do
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(without: :confirm_held_version) }
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(confirm_held_version: "") }
    assert_refused(Operations::Integrations::ConfirmHrisLeavings::CHANGED) { call(confirm_held_version: @hold.held_version.chop) }
  end

  should "never match a hold that has no version, even when the call carries none" do
    unversioned = HrisSyncIssue.new(counts: {})
    [ {}, { confirm_held_version: "" } ].each do |version|
      operation = ActsAsTenant.with_tenant(@tenant) do
        Operations::Integrations::ConfirmHrisLeavings.new(
          context: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person),
          params: { hold_id: @hold.id, confirm_would_leave: 7, confirm_employed: 40, confirm_missing: 4, confirm_inactive: 3,
                    confirm_first_seen_on: "2026-12-01" }.merge(version)
        )
      end

      assert_nil unversioned.held_version
      assert_not operation.send(:shows_same_people?, unversioned)
    end
  end

  should "never lock or confirm another tenant's hold" do
    other = create(:tenant)
    elsewhere = ActsAsTenant.with_tenant(other) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                         people_digest: DIGEST, today: Date.new(2026, 12, 1))
    end
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.clear_leavings_held }

    assert_refused(Operations::Integrations::ConfirmHrisLeavings::NOTHING_HELD) { call(hold_id: elsewhere.id) }
    assert ActsAsTenant.without_tenant { HrisLeavingsConfirmation.none? }
  end

  should "refuse when nothing is held" do
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.clear_leavings_held }

    assert_refused(Operations::Integrations::ConfirmHrisLeavings::NOTHING_HELD) { call }
  end

  should "refuse a hold from a response that held nobody, which only the connection can settle" do
    ActsAsTenant.with_tenant(@tenant) do
      @hold = HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 7, inactive: 0, employed: 7,
                                                 returned_nobody: true)
    end

    assert_refused(Operations::Integrations::ConfirmHrisLeavings::RETURNED_NOBODY) { call(confirm_employed: 7, confirm_missing: 7, confirm_inactive: 0) }
  end

  should "refuse a hold recorded with no people digest, which no confirmation could be checked against" do
    ActsAsTenant.with_tenant(@tenant) do
      @hold = HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                                 today: Date.new(2026, 12, 1))
    end

    assert_refused(Operations::Integrations::ConfirmHrisLeavings::RECORDED_BEFORE) { call }
    assert_equal "This hold was recorded before it could be confirmed; the next sync will record it again.",
                 Operations::Integrations::ConfirmHrisLeavings::RECORDED_BEFORE
  end

  should "refuse while a sync's shortfall on this hold stands, until the next sync weighs it again" do
    ActsAsTenant.with_tenant(@tenant) do
      confirmation, = HrisLeavingsConfirmation.confirm!(@hold, user_id: @admin.user_id)
      confirmation.record_attempt!(correlation_id: "run-1")
      confirmation.fall_short!(correlation_id: "run-1", counts: @hold.counts.merge("would_leave" => 5, "missing" => 2))
    end

    error = assert_raises(Operations::Base::ParameterError) { call }
    assert_equal Operations::Integrations::ConfirmHrisLeavings::FELL_SHORT, error.message
    assert_equal 1, confirmations.size
    assert_no_enqueued_jobs only: HrisSyncJob
  end

  should "refuse while the HRIS sync is not configured" do
    @tenant.hris_config.sync_enabled = false
    @tenant.save!

    assert_refused(Operations::Integrations::ConfirmHrisLeavings::NOT_CONFIGURED) { call }
  end

  should "refuse while the sync is refused for the organisation" do
    @tenant.update!(person_development_fed_at: nil)

    assert_refused(Hris::SyncRefused.for(@tenant).message) { call }
  end

  should "void a pending confirmation of an earlier hold and record this one" do
    ActsAsTenant.with_tenant(@tenant) { create(:hris_leavings_confirmation, hold_id: SecureRandom.uuid_v7) }

    call

    assert_equal %w[voided pending], confirmations.map(&:outcome)
    assert_equal @hold.id, confirmations.last.hold_id
  end
end
