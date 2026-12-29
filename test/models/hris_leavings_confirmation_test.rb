# frozen_string_literal: true

require "test_helper"

class HrisLeavingsConfirmationTest < ActiveSupport::TestCase
  COUNTS = { "would_leave" => 7, "missing" => 7, "inactive" => 0, "employed" => 12 }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.current_tenant = @tenant
    @confirmation = create(:hris_leavings_confirmation, counts: COUNTS)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  # A hold row as a sync left it, recorded without the sync that would void a
  # confirmation of another hold.
  def held(counts)
    HrisSyncIssue.create!(kind: "leavings_held", provider: "hibob", counts:, first_seen_on: Date.current, last_seen_on: Date.current)
  end

  def take(**changes)
    HrisLeavingsConfirmation.take_for(hold_id: @confirmation.hold_id, provider: "hibob", counts: COUNTS,
                                      people_digest: @confirmation.people_digest, connection: @tenant.hris_connection,
                                      syncing_as: Tenant.find(@tenant.id), **changes)
  end

  context "validations" do
    subject { @confirmation }

    should validate_inclusion_of(:outcome).in_array(HrisLeavingsConfirmation::OUTCOMES)
    should validate_presence_of(:hold_id)
    should validate_presence_of(:people_digest)
    should validate_presence_of(:confirmed_by_user_id)
  end

  should "refuse in the database a void reason on any outcome but voided, or an unknown one" do
    @confirmation.update_columns(outcome: "voided", void_reason: "operator", settled_at: Time.current)

    %w[pending applied attempted].each do |outcome|
      settled = outcome == "pending" ? nil : Time.current
      error = assert_raises(ActiveRecord::CheckViolation, outcome) do
        @confirmation.class.transaction(requires_new: true) do
          @confirmation.update_columns(outcome:, settled_at: settled, settled_correlation_id: "run-1", settled_counts: COUNTS)
        end
      end
      assert_match "hris_leavings_confirmations_void_reason", error.message
    end
    error = assert_raises(ActiveRecord::CheckViolation) do
      @confirmation.class.transaction(requires_new: true) { @confirmation.update_columns(void_reason: "admin") }
    end
    assert_match "hris_leavings_confirmations_void_reason", error.message
    assert_equal %w[voided operator], @confirmation.reload.values_at(:outcome, :void_reason)
  end

  should "allow one pending confirmation per tenant" do
    assert_raises(ActiveRecord::RecordNotUnique) { create(:hris_leavings_confirmation) }

    ActsAsTenant.with_tenant(create(:tenant)) { assert create(:hris_leavings_confirmation).persisted? }
  end

  context ".people_digest" do
    should "name the same people the same way in any order, and differ when one is swapped" do
      a, b, c = Array.new(3) { SecureRandom.uuid_v7 }

      assert_equal HrisLeavingsConfirmation.people_digest(@tenant, "hibob", [ a, b ]),
                   HrisLeavingsConfirmation.people_digest(@tenant, "hibob", [ b, a ])
      assert_not_equal HrisLeavingsConfirmation.people_digest(@tenant, "hibob", [ a, b ]),
                       HrisLeavingsConfirmation.people_digest(@tenant, "hibob", [ a, c ])
      assert_not_equal HrisLeavingsConfirmation.people_digest(@tenant, "hibob", [ a, b ]),
                       HrisLeavingsConfirmation.people_digest(create(:tenant), "hibob", [ a, b ])
      assert_no_match(/#{a}/, HrisLeavingsConfirmation.people_digest(@tenant, "hibob", [ a ]))
    end
  end

  context ".pending_for" do
    setup do
      @hold = held(COUNTS.merge("people_digest" => "d" * 64))
      @confirmation.update_columns(hold_id: @hold.id)
    end

    should "give the pending confirmation of exactly this hold" do
      assert_equal @confirmation, HrisLeavingsConfirmation.pending_for(@hold)
    end

    should "give it when only the employed total moved, as a run that brought someone back records" do
      @hold.update_columns(counts: @hold.counts.merge("employed" => 13))

      assert_equal @confirmation, HrisLeavingsConfirmation.pending_for(@hold)
    end

    should "give nothing, and settle nothing, when the hold reads anything else" do
      held = COUNTS.merge("people_digest" => "d" * 64)
      {
        provider: HrisSyncIssue.new(id: @hold.id, provider: "bamboohr", counts: held),
        counts: HrisSyncIssue.new(id: @hold.id, provider: "hibob", counts: held.merge("missing" => 6, "inactive" => 1)),
        people: HrisSyncIssue.new(id: @hold.id, provider: "hibob", counts: held.merge("people_digest" => "e" * 64)),
        none: nil
      }.each { |key, hold| assert_nil HrisLeavingsConfirmation.pending_for(hold), key }
      assert @confirmation.reload.pending?
    end
  end

  context ".pending_for under another HRIS account" do
    setup do
      @hold = held(COUNTS.merge("people_digest" => "d" * 64))
      @confirmation.update_columns(hold_id: @hold.id)
    end

    should "give it still while the tenant in memory holds an account a refused save left typed" do
      @tenant.assign_attributes(hris_credentials: { "service_user_id" => "svc-2", "api_token" => "typed-token" })

      assert_equal @confirmation, HrisLeavingsConfirmation.pending_for(@hold)
    end

    should "give nothing, and settle nothing, once another account is saved or for one with no account digest" do
      @tenant.update_columns(hris_credentials: { "service_user_id" => "svc-2", "api_token" => "another-token" })
      assert_nil HrisLeavingsConfirmation.pending_for(@hold), "another account"

      @confirmation.update_columns(connection_digest: nil)
      assert_nil HrisLeavingsConfirmation.pending_for(@hold), "no account digest"
      assert @confirmation.reload.pending?
    end
  end

  context ".confirm!" do
    setup do
      @hold = held(COUNTS.merge("people_digest" => "d" * 64))
      @confirmation.update_columns(hold_id: @hold.id, hold_first_seen_on: @hold.first_seen_on)
    end

    should "keep the pending confirmation given under the account as it reads now" do
      assert_equal [ @confirmation, false ], HrisLeavingsConfirmation.confirm!(@hold, user_id: SecureRandom.uuid_v7)
    end

    should "void one given under another account, and confirm again under the account as it reads now" do
      Tenant.find(@tenant.id).update_columns(hris_credentials: { "service_user_id" => "svc-2", "api_token" => "another-token" })

      confirmation, created = HrisLeavingsConfirmation.confirm!(@hold, user_id: SecureRandom.uuid_v7)

      assert created
      assert @confirmation.reload.voided?
      assert_equal Tenant.find(@tenant.id).hris_connection.digest, confirmation.connection_digest
      assert_not_equal @confirmation.connection_digest, confirmation.connection_digest
    end
  end

  context ".take_for" do
    should "give the pending confirmation when hold, provider, counts and people all match, and write nothing" do
      assert_equal @confirmation, take
      assert @confirmation.reload.pending?
    end

    should "give it whatever the run's employed total, as the held run may have brought someone back" do
      assert_equal @confirmation, take(counts: COUNTS.merge("employed" => 13))
      assert_equal @confirmation, take(counts: COUNTS.merge("employed" => 9))
      assert @confirmation.reload.pending?
    end

    should "void it, keeping what the run read, when anything differs" do
      {
        hold_id: SecureRandom.uuid_v7,
        provider: "bamboohr",
        counts: COUNTS.merge("missing" => 6, "inactive" => 1),
        people_digest: "e" * 64
      }.each do |key, value|
        @confirmation.update_columns(outcome: "pending", void_reason: nil, settled_at: nil, settled_counts: nil)

        assert_nil take(key => value), key
        @confirmation.reload
        assert @confirmation.voided?, key
        assert @confirmation.settled_at, key
        assert_equal(key == :counts ? value : COUNTS, @confirmation.settled_counts, key)
      end
    end

    should "void it when the run reads another HRIS account, or it was given before confirmations carried one" do
      {
        "another account" => -> { take(connection: Tenant::HrisConnection.new(digest: "f" * 64, legacy_digest: "e" * 64)) },
        "no account digest" => -> { @confirmation.update_columns(connection_digest: nil) && take }
      }.each do |key, run|
        @confirmation.update_columns(outcome: "pending", void_reason: nil, settled_at: nil, settled_counts: nil)

        assert_nil run.(), key
        assert_equal %w[voided hold_changed], @confirmation.reload.values_at(:outcome, :void_reason), key
      end
    end

    should "take one given under the digest a release before this one stored for the current account" do
      @confirmation.update_columns(connection_digest: @tenant.hris_connection.legacy_digest)

      assert_equal @confirmation, take
    end

    should "take it after a new API token is saved for the same service user" do
      Tenant.find(@tenant.id).update_hris!(api_token: "tok-rotated")

      assert_equal @confirmation, take(connection: Tenant.find(@tenant.id).hris_connection, syncing_as: Tenant.find(@tenant.id))
      assert @confirmation.reload.pending?
    end

    should "give nothing, and void nothing, to a run the settings it began with no longer drive" do
      stale = Tenant.find(@tenant.id)
      @tenant.update_columns(hris_settings_generation: @tenant.hris_settings_generation + 1)

      assert_nil take(syncing_as: stale, people_digest: "e" * 64)
      assert @confirmation.reload.pending?
    end

    should "settle it attempted, not voided, when a run had set out to apply it and anything differs" do
      @confirmation.record_attempt!(correlation_id: "run-1")

      assert_nil take(people_digest: "e" * 64)
      assert @confirmation.reload.attempted?
    end

    should "give nothing when nothing is pending" do
      @confirmation.update_columns(outcome: "voided", settled_at: Time.current)

      assert_nil take
    end

    should "lock the pending row it reads, so a void waits for the run that takes it" do
      sql = []
      callback = ->(*, payload) { sql << payload[:sql] }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        HrisLeavingsConfirmation.transaction { take }
      end

      assert sql.any? { it.include?("hris_leavings_confirmations") && it.include?("FOR UPDATE") }, sql.join("\n")
    end

    should "leave another tenant's confirmation alone" do
      other = ActsAsTenant.with_tenant(create(:tenant)) { create(:hris_leavings_confirmation) }

      take(people_digest: "e" * 64)

      assert ActsAsTenant.without_tenant { other.reload.pending? }
    end
  end

  # The tables a block locks FOR UPDATE, in the order it locks them.
  def locked_tables(&)
    locks = []
    callback = ->(*, payload) { locks << payload[:sql] if payload[:sql].include?("FOR UPDATE") }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &)
    locks.map { it[/FROM "(\w+)"/, 1] }.uniq
  end

  context "#apply!" do
    setup do
      @hold = held(COUNTS)
      @confirmation.update_columns(hold_id: @hold.id)
    end

    should "mark it applied with the run's correlation id and counts, and clear the hold" do
      assert @confirmation.apply!(correlation_id: "run-1", counts: COUNTS)

      @confirmation.reload
      assert @confirmation.applied?
      assert_equal [ "run-1", COUNTS ], [ @confirmation.settled_correlation_id, @confirmation.settled_counts ]
      assert @confirmation.settled_at
      assert_nil HrisSyncIssue.leavings_held
    end

    should "lock the hold before the confirmation, in the order a confirming admin takes them" do
      assert_equal %w[hris_sync_issues hris_leavings_confirmations],
                   locked_tables { @confirmation.apply!(correlation_id: "run-1", counts: COUNTS) }
    end

    should "change nothing once it is no longer pending" do
      HrisLeavingsConfirmation.void_pending!

      assert_not @confirmation.apply!(correlation_id: "run-1", counts: COUNTS)
      assert @confirmation.reload.voided?
      assert_nil @confirmation.settled_correlation_id
      assert HrisSyncIssue.leavings_held
    end
  end

  context "#record_attempt!" do
    should "keep every attempt in order, and leave it pending" do
      assert @confirmation.record_attempt!(correlation_id: "run-1")
      assert @confirmation.record_attempt!(correlation_id: "run-2")

      assert @confirmation.reload.pending?
      assert_equal %w[run-1 run-2], @confirmation.attempts.pluck("correlation_id")
      assert @confirmation.attempts.all? { it["at"].present? }
    end

    should "record nothing on a settled confirmation" do
      HrisLeavingsConfirmation.void_pending!

      assert_not @confirmation.record_attempt!(correlation_id: "run-1")
      assert_empty @confirmation.reload.attempts
    end
  end

  context "#record_written!" do
    WRITTEN = { "would_leave" => 2, "missing" => 2, "inactive" => 0, "employed" => 12 }.freeze

    setup do
      @confirmation.record_attempt!(correlation_id: "run-1")
      @confirmation.record_attempt!(correlation_id: "run-2")
      HrisLeavingsConfirmation.void_pending!
      @settled = @confirmation.reload.attributes.slice("outcome", "settled_at", "settled_counts", "settled_correlation_id")
    end

    should "write the counts onto that run's own entry only, leaving the outcome and settled fields" do
      assert @confirmation.record_written!(correlation_id: "run-2", counts: WRITTEN)

      @confirmation.reload
      assert_equal [ nil, WRITTEN ], @confirmation.attempts.pluck("written")
      assert_equal %w[run-1 run-2], @confirmation.attempts.pluck("correlation_id")
      assert_equal @settled, @confirmation.attributes.slice("outcome", "settled_at", "settled_counts", "settled_correlation_id")
    end

    should "write once, and nothing for a run with no attempt or a row that is gone" do
      assert @confirmation.record_written!(correlation_id: "run-2", counts: WRITTEN)
      assert_not @confirmation.record_written!(correlation_id: "run-2", counts: COUNTS)
      assert_not @confirmation.record_written!(correlation_id: "run-3", counts: WRITTEN)
      assert_equal WRITTEN, @confirmation.reload.attempts.last["written"]

      @confirmation.delete
      assert_not @confirmation.record_written!(correlation_id: "run-1", counts: WRITTEN)
    end
  end

  context "#record_written! for a run a retry began twice" do
    should "write the counts once, onto its latest entry" do
      written = { "would_leave" => 2, "missing" => 2, "inactive" => 0, "employed" => 12 }
      @confirmation.record_attempt!(correlation_id: "job-1")
      @confirmation.record_attempt!(correlation_id: "job-1")
      HrisLeavingsConfirmation.void_pending!

      assert @confirmation.record_written!(correlation_id: "job-1", counts: written)
      assert_not @confirmation.record_written!(correlation_id: "job-1", counts: COUNTS)
      assert_equal [ nil, written ], @confirmation.reload.attempts.pluck("written")
    end
  end

  context "#fall_short!" do
    setup do
      @written = COUNTS.merge("would_leave" => 5, "missing" => 5)
      @hold = held(COUNTS)
      @confirmation.update_columns(hold_id: @hold.id)
      @confirmation.record_attempt!(correlation_id: "run-1")
    end

    should "settle it attempted with the run and the counts it wrote, never applied, and keep the hold" do
      assert @confirmation.fall_short!(correlation_id: "run-1", counts: @written)

      @confirmation.reload
      assert @confirmation.attempted?
      assert_equal [ "run-1", @written ], [ @confirmation.settled_correlation_id, @confirmation.settled_counts ]
      assert @confirmation.settled_at
      assert HrisSyncIssue.leavings_held
    end

    should "lock the hold before the confirmation, in the order a confirming admin takes them" do
      assert_equal %w[hris_sync_issues hris_leavings_confirmations],
                   locked_tables { @confirmation.fall_short!(correlation_id: "run-1", counts: @written) }
    end

    should "leave the hold unconfirmable until the next sync records it again" do
      @hold.update!(counts: @hold.counts.merge("people_digest" => "d" * 64))
      assert @hold.confirmable?

      @confirmation.fall_short!(correlation_id: "run-1", counts: @written)

      assert_not HrisSyncIssue.leavings_held.confirmable?
      assert_match "The next sync weighs the rest again, and they can be confirmed then.", HrisSyncIssue.leavings_held.leavings_held_message
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 2, missing: 2, inactive: 0, employed: 12,
                                         people_digest: "d" * 64)
      assert HrisSyncIssue.leavings_held.confirmable?
    end

    should "change nothing once it is no longer pending" do
      HrisLeavingsConfirmation.void_pending!

      assert_not @confirmation.fall_short!(correlation_id: "run-1", counts: @written)
      assert_nil @confirmation.reload.settled_correlation_id
    end
  end

  context ".void_pending!" do
    should "void only the pending confirmation, recording what voided it" do
      HrisLeavingsConfirmation.void_pending!(counts: COUNTS)

      assert @confirmation.reload.voided?
      assert_equal [ COUNTS, "hold_changed" ], [ @confirmation.settled_counts, @confirmation.void_reason ]
    end

    should "record the reason it is given, as below_brake for a run under the brake" do
      HrisLeavingsConfirmation.void_pending!(counts: COUNTS, reason: "below_brake")

      assert_equal [ "voided", "below_brake" ], @confirmation.reload.values_at(:outcome, :void_reason)
    end

    should "refuse a reason it doesn't know, and void nothing" do
      assert_raises(ArgumentError) { HrisLeavingsConfirmation.void_pending!(reason: "tired") }
      assert @confirmation.reload.pending?
    end

    should "keep no reason, below_brake or other, on a row a run attempted" do
      @confirmation.record_attempt!(correlation_id: "run-1")

      HrisLeavingsConfirmation.void_pending!(counts: COUNTS, reason: "below_brake")

      assert_equal [ "attempted", nil ], @confirmation.reload.values_at(:outcome, :void_reason)
    end

    should "be held by the database to the reasons it knows" do
      assert_raises(ActiveRecord::StatementInvalid) do
        @confirmation.update_columns(outcome: "voided", void_reason: "tired", settled_at: Time.current)
      end
    end

    should "settle it attempted once a run set out to apply it" do
      @confirmation.record_attempt!(correlation_id: "run-1")

      HrisLeavingsConfirmation.void_pending!(counts: COUNTS)

      @confirmation.reload
      assert @confirmation.attempted?
      assert_equal [ COUNTS, [ "run-1" ] ], [ @confirmation.settled_counts, @confirmation.attempts.pluck("correlation_id") ]
      assert_nil @confirmation.void_reason
      assert @confirmation.settled_at
    end
  end

  context "tenant scope" do
    setup do
      @other = ActsAsTenant.with_tenant(create(:tenant)) { create(:hris_leavings_confirmation) }
    end

    should "refuse every method with no current tenant, and change no row" do
      ActsAsTenant.current_tenant = nil
      rows = -> { HrisLeavingsConfirmation.unscoped.order(:id).pluck(:id, :outcome, :attempts) }
      before = rows.call

      assert_raises(ActsAsTenant::Errors::NoTenantSet) { take }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { HrisLeavingsConfirmation.void_pending! }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { @confirmation.record_attempt!(correlation_id: "run-1") }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { @confirmation.apply!(correlation_id: "run-1", counts: COUNTS) }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { HrisLeavingsConfirmation.pending_one }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { HrisLeavingsConfirmation.last_settled }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { @confirmation.confirmed_by }
      assert_equal before, rows.call
    end

    should "neither take nor void another tenant's confirmation when this tenant has none" do
      @confirmation.update_columns(outcome: "voided", settled_at: Time.current)

      assert_nil take(hold_id: @other.hold_id, people_digest: @other.people_digest)
      HrisLeavingsConfirmation.void_pending!

      assert ActsAsTenant.without_tenant { @other.reload.pending? }
    end

    should "give neither the pending nor the settled confirmation of another tenant" do
      assert_equal @confirmation, HrisLeavingsConfirmation.pending_one
      assert_nil HrisLeavingsConfirmation.last_settled

      ActsAsTenant.without_tenant { @other.update_columns(outcome: "voided", settled_at: 1.minute.from_now) }
      @confirmation.update_columns(outcome: "voided", settled_at: Time.current)

      assert_nil HrisLeavingsConfirmation.pending_one
      assert_equal @confirmation, HrisLeavingsConfirmation.last_settled
    end

    should "name a confirmer who belongs to both tenants by this tenant's membership alone" do
      user = create(:user)
      here = create(:tenant_user, tenant: @tenant, user:, person: create(:person, tenant: @tenant, name: "Ada Here"))
      ActsAsTenant.with_tenant(@other.tenant) do
        create(:tenant_user, tenant: @other.tenant, user:, person: create(:person, tenant: @other.tenant, name: "Bea There"))
      end
      @confirmation.update_columns(confirmed_by_user_id: user.id)

      assert_equal({ id: user.id, name: "Ada Here" }, @confirmation.confirmed_by)

      here.destroy!
      assert_equal({ id: user.id, name: Person::FORMER_MEMBER }, @confirmation.confirmed_by)
      ActsAsTenant.with_tenant(@other.tenant) do
        assert_raises(HrisLeavingsConfirmation::WrongTenant) { @confirmation.confirmed_by }
      end
    end

    should "name a current member with no linked person as an admin, never a former member" do
      user = create(:user)
      membership = create(:tenant_user, tenant: @tenant, user:, role: :admin, person: nil)
      @confirmation.update_columns(confirmed_by_user_id: user.id)

      assert_equal({ id: user.id, name: HrisLeavingsConfirmation::AN_ADMIN }, @confirmation.confirmed_by)
      assert_equal "An admin", HrisLeavingsConfirmation::AN_ADMIN

      membership.update_columns(forgotten_at: Time.current)
      assert_equal({ id: user.id, name: Person::FORMER_MEMBER }, @confirmation.confirmed_by)
    end

    should "name a platform admin who confirmed with no membership only as a platform admin, whatever they become" do
      user = create(:user, global_admin: true)
      @confirmation.update_columns(confirmed_by_user_id: user.id, confirmed_as_platform_admin: true)

      assert_equal({ id: user.id, name: HrisLeavingsConfirmation::PLATFORM_ADMIN }, @confirmation.confirmed_by)

      user.update_columns(global_admin: false)
      create(:tenant_user, tenant: @tenant, user:, person: create(:person, tenant: @tenant, name: "Pat Joined"))
      assert_equal({ id: user.id, name: HrisLeavingsConfirmation::PLATFORM_ADMIN }, @confirmation.confirmed_by)
    end

    should "refuse to record an attempt on, or apply, another tenant's row" do
      assert_raises(HrisLeavingsConfirmation::WrongTenant) { @other.record_attempt!(correlation_id: "run-1") }
      assert_raises(HrisLeavingsConfirmation::WrongTenant) { @other.apply!(correlation_id: "run-1", counts: COUNTS) }

      ActsAsTenant.without_tenant do
        assert @other.reload.pending?
        assert_empty @other.attempts
      end
    end
  end

  should "match on the four held counts alone, whatever else either side carries" do
    @confirmation.update_columns(counts: COUNTS.merge("people_digest" => "x" * 64, "returned_nobody" => false))

    assert_equal @confirmation, take(counts: COUNTS.merge("people_digest" => "y" * 64))
    assert_equal @confirmation, take(counts: COUNTS.transform_keys(&:to_sym))
    assert @confirmation.reload.pending?
  end

  should "refuse an applied row that names no run, even with the counts it settled" do
    error = assert_raises(ActiveRecord::StatementInvalid) do
      @confirmation.update_columns(outcome: "applied", settled_at: Time.current, settled_counts: COUNTS)
    end
    assert_match "hris_leavings_confirmations_applied_names_its_run", error.message
  end
end
