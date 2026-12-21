# frozen_string_literal: true

require "test_helper"

class HrisSyncIssueTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
  end

  teardown { ActsAsTenant.current_tenant = nil }

  subject { HrisSyncIssue.new(tenant: @tenant, provider: "hibob", kind: "in_structure", unit_id: SecureRandom.uuid_v7, first_seen_on: Date.current, last_seen_on: Date.current) }

  context "validations" do
    should validate_presence_of(:provider)
    should validate_presence_of(:unit_id)
    should validate_inclusion_of(:kind).in_array(HrisSyncIssue::KINDS)
  end

  context ".replace_in_structure" do
    should "leave alone the issues for units the sync didn't read" do
      unread = subject.tap(&:save!)

      HrisSyncIssue.replace_in_structure(provider: "hibob", unit_ids: [ SecureRandom.uuid_v7 ], reported: [], today: Date.current)

      assert HrisSyncIssue.exists?(unread.id)
    end
  end

  context ".replace_refused_fields" do
    setup do
      @salary = Hris::Field.new(id: "payroll.salary.base", name: "Salary", kind: :text, category: "payroll", field_type: "currency")
    end

    should "keep the day a field was first refused, and start again for a new field" do
      replace(refused("level_field", "payroll.salary.base", @salary), today: Date.new(2026, 12, 1))
      replace(refused("level_field", "payroll.salary.base", @salary), today: Date.new(2026, 12, 8))
      assert_equal [ Date.new(2026, 12, 1), Date.new(2026, 12, 8), "Salary" ],
        HrisSyncIssue.find_by!(setting: "level_field").values_at(:first_seen_on, :last_seen_on, :field_label)

      replace(refused("level_field", "root.dateOfBirth"), today: Date.new(2026, 12, 9))
      issue = HrisSyncIssue.find_by!(setting: "level_field")
      assert_equal [ Date.new(2026, 12, 9), "root.dateOfBirth", nil ], issue.values_at(:first_seen_on, :field_id, :field_label)
    end

    should "remove the issues a sync no longer finds, but keep a structure level's while levels went unread" do
      level = "level:#{SecureRandom.uuid_v7}"
      replace(refused("fact:country", "payroll.salary.base"), refused(level, "payroll.salary.base"), today: Date.current)

      replace(today: Date.current, keep_levels: true)
      assert_equal [ level ], HrisSyncIssue.pluck(:setting)

      replace(today: Date.current)
      assert_not HrisSyncIssue.exists?
    end

    should "refuse to run with no tenant, so it can't remove another tenant's issues" do
      replace(refused("fact:country", "payroll.salary.base"), today: Date.current)
      ActsAsTenant.current_tenant = nil

      assert_raises(ActsAsTenant::Errors::NoTenantSet) { replace(today: Date.current) }
      assert_equal 1, HrisSyncIssue.unscoped.where(tenant: @tenant, kind: "refused_field").count
    end

    should "need a setting and a field" do
      issue = HrisSyncIssue.new(provider: "hibob", kind: "refused_field", first_seen_on: Date.current, last_seen_on: Date.current)

      assert_not issue.valid?
      assert_includes issue.errors.attribute_names, :setting
      assert_includes issue.errors.attribute_names, :field_id
    end
  end

  context ".check_no_admin" do
    setup do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
    end

    should "report a failure handled, without raising, when no tenant is set" do
      reported = []
      ActsAsTenant.current_tenant = nil
      Rails.error.stub(:report, ->(error, **options) { reported << [ error, options ] }) do
        assert_nil HrisSyncIssue.check_no_admin
      end

      error, options = reported.sole
      assert_instance_of NoMethodError, error
      assert_equal [ true, { tenant_id: nil } ], options.values_at(:handled, :context)
    end

    should "record nothing while an admitted admin remains, or for a tenant with no members" do
      HrisSyncIssue.check_no_admin
      assert_not HrisSyncIssue.exists?(kind: "no_admin")

      ActsAsTenant.with_tenant(create(:tenant)) do
        HrisSyncIssue.check_no_admin
        assert_not HrisSyncIssue.exists?(kind: "no_admin")
      end
    end

    # The only admin membership with no login is a forgotten one: the table refuses any other.
    should "count admins as a marked leaving does, an admin membership with no login included" do
      TenantUser.unscoped.create!(tenant: @tenant, role: :admin, user: nil, forgotten_at: Time.current)

      assert_equal [ @admin ], TenantUser.admitted_admins.to_a
      assert @admin.person.leaving_ends_every_admin?

      @admin.person.update_columns(status: "inactive")
      HrisSyncIssue.check_no_admin
      assert HrisSyncIssue.exists?(kind: "no_admin")
    end

    should "record the issue when the last admin is a login with no person whose address names a leaver" do
      @admin.update_columns(person_id: nil)
      @admin.user.update_columns(email: "gone@example.com")
      create(:person, tenant: @tenant, email: "gone@example.com", status: "inactive")

      HrisSyncIssue.check_no_admin

      assert HrisSyncIssue.exists?(kind: "no_admin")
    end

    should "report once, by tenant id alone, when the last admitted admin leaves, and not again while it lasts" do
      @admin.person.update!(status: "inactive")
      reported = []
      report = ->(error, **options) { reported << [ error, options ] }

      Rails.error.stub(:report, report) do
        HrisSyncIssue.check_no_admin(today: Date.new(2026, 12, 1))
        HrisSyncIssue.check_no_admin(today: Date.new(2026, 12, 2))
      end

      error, options = reported.sole
      assert_instance_of HrisSyncIssue::NoAdmin, error
      assert options[:handled]
      assert_equal({ tenant_id: @tenant.id }, options[:context])
      issue = HrisSyncIssue.find_by!(kind: "no_admin")
      assert_equal [ "espalia", Date.new(2026, 12, 1), Date.new(2026, 12, 2) ], [ issue.provider, issue.first_seen_on, issue.last_seen_on ]
      assert_nil issue.unit_id
      assert_nil issue.user_id
    end

    should "leave no row and no report when the caller's transaction rolls back" do
      @admin.person.update!(status: "inactive")
      reported = []

      Rails.error.stub(:report, ->(error, **) { reported << error }) do
        HrisSyncIssue.transaction do
          HrisSyncIssue.check_no_admin
          assert HrisSyncIssue.exists?(kind: "no_admin")
          raise ActiveRecord::Rollback
        end
      end

      assert_not HrisSyncIssue.exists?(kind: "no_admin")
      assert_empty reported
    end

    should "clear once an admitted admin exists again, and report afresh if it recurs" do
      @admin.person.update!(status: "inactive")
      reported = []
      Rails.error.stub(:report, ->(error, **) { reported << error }) do
        HrisSyncIssue.check_no_admin
        @admin.person.update!(status: "active")
        HrisSyncIssue.check_no_admin
        assert_not HrisSyncIssue.exists?(kind: "no_admin")

        @admin.person.update!(status: "inactive")
        HrisSyncIssue.check_no_admin
      end

      assert_equal 2, reported.size
      assert_equal 1, HrisSyncIssue.where(kind: "no_admin").count
    end

    should "refuse a no_admin row that names a unit or a login" do
      [ { unit_id: SecureRandom.uuid_v7 }, { user_id: SecureRandom.uuid_v7 } ].each do |named|
        error = assert_raises(ActiveRecord::CheckViolation) do
          HrisSyncIssue.transaction(requires_new: true) do
            HrisSyncIssue.insert!({ id: SecureRandom.uuid_v7, tenant_id: @tenant.id, kind: "no_admin", provider: "espalia",
                                    first_seen_on: Date.current, last_seen_on: Date.current, **named })
          end
        end
        assert_match "hris_sync_issues_names_what_its_kind_needs", error.message
      end
    end
  end

  context "leavings_held" do
    should "void a pending confirmation once the hold it confirmed reads other people, and keep one that still answers it" do
      record_held(people_digest: "d" * 64)
      kept = HrisLeavingsConfirmation.confirm!(HrisSyncIssue.leavings_held, user_id: create(:user).id).first

      record_held(people_digest: "d" * 64)
      assert kept.reload.pending?

      record_held(people_digest: "e" * 64)
      assert_equal [ "voided", { "would_leave" => 7, "missing" => 7, "inactive" => 0, "employed" => 40 } ],
                   [ kept.reload.outcome, kept.settled_counts ]
      assert_nil HrisLeavingsConfirmation.pending_one
    end

    should "keep one row for the tenant, by counts alone, with the day it first held" do
      record_held(today: Date.new(2026, 12, 1), would_leave: 6, missing: 4, inactive: 2)
      record_held(today: Date.new(2026, 12, 3))

      issue = HrisSyncIssue.leavings_held
      assert_equal 1, HrisSyncIssue.where(kind: "leavings_held").count
      assert_equal({ "would_leave" => 7, "missing" => 7, "inactive" => 0, "employed" => 40 }, issue.counts)
      assert_equal [ Date.new(2026, 12, 1), Date.new(2026, 12, 3) ], [ issue.first_seen_on, issue.last_seen_on ]
      assert_equal [ nil, nil, nil ], [ issue.person_id, issue.unit_id, issue.user_id ]
    end

    should "clear only the current tenant's row" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) { record_held }
      record_held

      HrisSyncIssue.clear_leavings_held

      assert_nil HrisSyncIssue.leavings_held
      assert ActsAsTenant.with_tenant(other) { HrisSyncIssue.leavings_held }
    end

    should "refuse to record, read or clear outside a tenant" do
      record_held
      ActsAsTenant.current_tenant = nil

      assert_raises(ActsAsTenant::Errors::NoTenantSet) { record_held }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { HrisSyncIssue.leavings_held }
      assert_raises(ActsAsTenant::Errors::NoTenantSet) { HrisSyncIssue.clear_leavings_held }
    end

    should "stay out of what the other kinds' readers return" do
      record_held

      assert_empty HrisSyncIssue.rows
      assert_empty HrisSyncIssue.login_rows
      HrisSyncIssue.check_no_admin
      assert HrisSyncIssue.leavings_held
    end

    should "say what was held, that leavers keep their access, and what to do" do
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3, people_digest: "e" * 64)
      record_held(today: Date.new(2026, 12, 3), missing: 4, inactive: 3, people_digest: "e" * 64)

      assert_equal "Since 1 Dec 2026, HRIS syncs have held back leavings: 7 of 40 employed people would have left " \
                   "at once (4 missing from HiBob, 3 marked inactive), more than the sync lets go in one run. Anyone who " \
                   "has really left keeps their access until a sync lets the leavings through. Last held on 3 Dec 2026. " \
                   "If this is a real change, an admin can let these leavings through once from the HRIS page.",
                   HrisSyncIssue.leavings_held.leavings_held_message
    end

    should "not say nobody was marked as left once a confirmed sync fell short, and say once what happens next" do
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3, people_digest: "e" * 64)
      HrisSyncIssue.leavings_held.stand_shortfall!("confirmation-1")

      assert_equal "Since 1 Dec 2026, HRIS syncs have held back leavings: 7 of 40 employed people would have left at once " \
                   "(4 missing from HiBob, 3 marked inactive), more than the sync lets go in one run. A sync let them " \
                   "through and couldn't write all of them. Anyone it didn't mark as left keeps their access until a sync " \
                   "lets the rest through. Last held on 1 Dec 2026. The next sync weighs the rest again, and they can be " \
                   "confirmed then.",
                   HrisSyncIssue.leavings_held.leavings_held_message
    end

    should "not say nobody was marked as left once a sync after a shortfall holds the rest again" do
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3, people_digest: "e" * 64)
      HrisSyncIssue.leavings_held.stand_shortfall!("confirmation-1")
      record_held(today: Date.new(2026, 12, 4), missing: 2, inactive: 0, people_digest: "f" * 64)

      issue = HrisSyncIssue.leavings_held
      assert_nil issue.shortfall_of
      assert_equal Date.new(2026, 12, 1), issue.first_seen_on
      assert_equal "Since 1 Dec 2026, HRIS syncs have held back leavings: 2 of 40 employed people would have left at once " \
                   "(2 missing from HiBob, 0 marked inactive), more than the sync lets go in one run. Anyone who has " \
                   "really left keeps their access until a sync lets the leavings through. Last held on 4 Dec 2026. " \
                   "If this is a real change, an admin can let these leavings through once from the HRIS page.",
                   issue.leavings_held_message
    end

    should "not ask an admin to let through leavings an admin has already confirmed" do
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3, people_digest: "e" * 64)
      HrisLeavingsConfirmation.confirm!(HrisSyncIssue.leavings_held, user_id: create(:user).id)

      message = HrisSyncIssue.leavings_held.leavings_held_message
      assert_match(/Last held on 1 Dec 2026\.\z/, message)
      assert_no_match(/an admin can let/, message)
    end

    should "say a hold recorded before it could be confirmed can be confirmed once the next sync records it" do
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3)

      assert_match(/Last held on 1 Dec 2026\. This hold was recorded before it could be confirmed\. The next sync records it again, and it can be confirmed then\.\z/,
                   HrisSyncIssue.leavings_held.leavings_held_message)
    end

    should "say the sync must be turned back on first while it is refused, as nobody can let the leavings through until then" do
      @tenant.update!(hris_config: build(:tenant, :with_hibob_config).hris_config,
                      hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                      org_graph_people_projected_at: Time.current)
      @tenant.hris_config.last_synced_at = 1.week.ago
      @tenant.save!
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3, people_digest: "e" * 64)

      assert_match(/Last held on 1 Dec 2026\. The HRIS sync is off, so nobody can let these leavings through yet\. The HRIS page says why, and how to turn it back on; then an admin can let them through once from there\.\z/,
                   HrisSyncIssue.leavings_held.leavings_held_message)

      HrisLeavingsConfirmation.confirm!(HrisSyncIssue.leavings_held, user_id: create(:user).id)

      assert_match(/Last held on 1 Dec 2026\. The HRIS sync is off, so nobody can let these leavings through yet\. The HRIS page says why, and how to turn it back on\.\z/,
                   HrisSyncIssue.leavings_held.reload.leavings_held_message,
                   "an admin has already confirmed, so the remedy doesn't ask one to")

      HrisLeavingsConfirmation.void_pending!
      @tenant.update!(person_development_fed_at: Time.current)

      assert_match(/If this is a real change, an admin can let these leavings through once from the HRIS page\.\z/,
                   HrisSyncIssue.leavings_held.reload.leavings_held_message)
    end

    should "say the provider returned nobody when a response held nobody" do
      record_held(today: Date.new(2026, 12, 1), missing: 3, employed: 3, returned_nobody: true)

      assert_equal "Since 1 Dec 2026, HRIS syncs have held back leavings: HiBob returned none of the 3 employed " \
                   "people. Anyone who has really left keeps their access until a sync lets the leavings through. Last " \
                   "held on 1 Dec 2026. Check the HRIS connection; leavings from an empty response can't be let through.",
                   HrisSyncIssue.leavings_held.leavings_held_message
    end

    should "give the counts when a response holds others but none of the employed people" do
      record_held(today: Date.new(2026, 12, 1), missing: 3, employed: 3)

      assert_match "3 of 3 employed people would have left at once (3 missing from HiBob, 0 marked inactive)",
                   HrisSyncIssue.leavings_held.leavings_held_message
      assert_not HrisSyncIssue.leavings_held.returned_nobody?
    end

    should "let only a hold with a people digest, from a response that held someone, be confirmed" do
      assert record_held(people_digest: "a" * 64).confirmable?
      assert_not record_held.confirmable?
      assert_not record_held(people_digest: "a" * 64, returned_nobody: true).confirmable?
    end

    should "keep the people digest beside the counts, read only through held_people_digest" do
      record_held(people_digest: "a" * 64)

      issue = HrisSyncIssue.leavings_held
      assert_equal "a" * 64, issue.held_people_digest
      assert_equal({ "would_leave" => 7, "missing" => 7, "inactive" => 0, "employed" => 40 },
                   issue.counts.slice(*HrisSyncIssue::HELD_COUNTS))
      assert_not_includes issue.leavings_held_message, "a" * 64
    end

    should "void the tenant's pending confirmation as it clears, and leave another tenant's" do
      other = create(:tenant)
      theirs = ActsAsTenant.with_tenant(other) { create(:hris_leavings_confirmation) }
      hold = record_held(people_digest: "a" * 64)
      ours = create(:hris_leavings_confirmation, hold_id: hold.id, counts: hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                                 people_digest: hold.held_people_digest)
      assert ours.reload.pending?

      HrisSyncIssue.clear_leavings_held

      assert_equal "voided", ours.reload.outcome
      assert_equal "pending", ActsAsTenant.with_tenant(other) { theirs.reload.outcome }
    end

    should "settle the tenant's pending confirmation attempted as it clears, once a run set out to apply it" do
      hold = record_held(people_digest: "a" * 64)
      ours = create(:hris_leavings_confirmation, hold_id: hold.id, counts: hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                                 people_digest: hold.held_people_digest)
      ours.record_attempt!(correlation_id: "run-1")
      assert ours.reload.pending?

      HrisSyncIssue.clear_leavings_held

      assert_equal "attempted", ours.reload.outcome
    end

    should "lock the hold before it settles the confirmation, in the order a confirming admin takes them" do
      create(:hris_leavings_confirmation)
      record_held
      sql = []
      callback = ->(*, payload) { sql << payload[:sql] }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { HrisSyncIssue.clear_leavings_held }

      hold_lock = sql.index { it.include?('FROM "hris_sync_issues"') && it.include?("FOR UPDATE") }
      settle = sql.index { it.start_with?('UPDATE "hris_leavings_confirmations"') }
      assert hold_lock && settle && hold_lock < settle, sql.join("\n")
    end
  end

  should "refuse to remove login_address issues unless named by exactly one of a person or a login" do
    assert_raises(ArgumentError) { HrisSyncIssue.remove_login_rows }
    assert_raises(ArgumentError) { HrisSyncIssue.remove_login_rows(person_id: SecureRandom.uuid, user_id: SecureRandom.uuid) }
  end

  private

  def record_held(today: Date.current, would_leave: nil, missing: 7, inactive: 0, employed: 40, **marks)
    HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: would_leave || missing + inactive, missing:, inactive:,
                                       employed:, today:, **marks)
  end

  def refused(setting, field_id, field = nil) = Hris::StoredFieldCheck::Refused.new(setting:, field_id:, field:)

  def replace(*found, today:, keep_levels: false)
    HrisSyncIssue.replace_refused_fields(provider: "hibob", refused: found, today:, keep_levels:)
  end
end
