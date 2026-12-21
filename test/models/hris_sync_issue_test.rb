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

    should "raise outside a tenant, before reading or writing a row, whether or not a day is passed" do
      ActsAsTenant.current_tenant = nil
      statements = []
      record = ->(*, payload) { statements << payload[:sql] unless payload[:name] == "SCHEMA" }

      ActiveSupport::Notifications.subscribed(record, "sql.active_record") do
        [ {}, { today: Date.current } ].each do |args|
          assert_raises(ActsAsTenant::Errors::NoTenantSet) { HrisSyncIssue.check_no_admin(**args) }
          assert_raises(ActsAsTenant::Errors::NoTenantSet) { HrisSyncIssue.check_one_admin(**args) }
        end
      end

      assert_empty statements
    end

    should "record nothing while an admitted admin remains, or for a tenant with no members" do
      HrisSyncIssue.check_no_admin
      assert_not HrisSyncIssue.exists?(kind: "no_admin")

      ActsAsTenant.with_tenant(create(:tenant)) do
        HrisSyncIssue.check_no_admin
        assert_not HrisSyncIssue.exists?(kind: "no_admin")
      end
    end

    should "clear a standing issue once every member has left, as for a tenant with no members" do
      @admin.person.update!(status: "inactive")
      HrisSyncIssue.check_no_admin
      assert HrisSyncIssue.exists?(kind: "no_admin")

      Person.update_all(status: "inactive")
      TenantUser.unscoped.create!(tenant: @tenant, role: :member, user: nil, forgotten_at: Time.current)
      HrisSyncIssue.check_no_admin

      assert_not TenantUser.admitted.exists?
      assert_not HrisSyncIssue.exists?(kind: "no_admin")
    end

    should "record once for a lone admitted member with no admin, person or not, and clear when the membership ends" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        member = create(:tenant_user, tenant: ActsAsTenant.current_tenant)
        reported = []

        Rails.error.stub(:report, ->(error, **) { reported << error }) do
          HrisSyncIssue.check_no_admin
          HrisSyncIssue.check_no_admin
        end
        assert_equal 1, HrisSyncIssue.where(kind: "no_admin").count
        assert_instance_of HrisSyncIssue::NoAdmin, reported.sole

        member.destroy!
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

  context ".check_one_admin" do
    setup do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @member = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
    end

    should "record the sole admin's login and tell them once, after commit, while it lasts" do
      HrisSyncIssue.check_one_admin(today: Date.new(2026, 12, 1))
      HrisSyncIssue.check_one_admin(today: Date.new(2026, 12, 2))

      issue = HrisSyncIssue.find_by!(kind: "one_admin")
      assert_equal [ "espalia", @admin.user_id, nil, Date.new(2026, 12, 1), Date.new(2026, 12, 2) ],
        issue.values_at(:provider, :user_id, :unit_id, :first_seen_on, :last_seen_on)
      event = sole_admin_events.sole
      assert_equal [ @admin.user ], event.notifications.map(&:recipient)
      assert_equal @tenant.id, event.params[:tenant_id]
    end

    should "name no one but the organisation in what it tells the admin" do
      @tenant.update!(name: "Acme")
      HrisSyncIssue.check_one_admin

      notification = sole_admin_events.sole.notifications.sole
      assert_equal "You're the only admin of Acme", notification.inbox_title
      assert_equal "While you're away, no one else can manage its members or settings. Make another member an admin.",
                   notification.inbox_body
      assert_equal %i[tenant_id tenant_name], sole_admin_events.sole.params.keys.sort
    end

    should "tell no one when the check's transaction rolls back" do
      HrisSyncIssue.transaction do
        HrisSyncIssue.check_one_admin
        assert HrisSyncIssue.exists?(kind: "one_admin")
        raise ActiveRecord::Rollback
      end

      assert_not HrisSyncIssue.exists?(kind: "one_admin")
      assert_empty sole_admin_events
    end

    should "clear when a second admin appears, and tell the admin again when it recurs" do
      HrisSyncIssue.check_one_admin
      @member.update_columns(role: "admin")
      HrisSyncIssue.check_one_admin
      assert_not HrisSyncIssue.exists?(kind: "one_admin")

      @member.update_columns(role: "member")
      HrisSyncIssue.check_one_admin

      assert HrisSyncIssue.exists?(kind: "one_admin")
      assert_equal [ @admin.user, @admin.user ], sole_admin_events.flat_map { it.notifications.map(&:recipient) }
    end

    should "record nothing while the only other member has no person, and clear once no other member is left" do
      @member.update_columns(person_id: nil)
      HrisSyncIssue.check_one_admin
      assert_not HrisSyncIssue.exists?(kind: "one_admin")

      @member.update_columns(person_id: create(:person, tenant: @tenant).id)
      HrisSyncIssue.check_one_admin
      assert HrisSyncIssue.exists?(kind: "one_admin")

      @member.person.update!(status: "inactive")
      HrisSyncIssue.check_one_admin
      assert_not HrisSyncIssue.exists?(kind: "one_admin")
    end

    should "move the row to a different sole admin and tell them, though the last one's row stands" do
      HrisSyncIssue.check_one_admin(today: Date.new(2026, 12, 1))
      @member.update_columns(role: "admin")
      @admin.update_columns(role: "member")

      HrisSyncIssue.check_one_admin(today: Date.new(2026, 12, 3))

      issue = HrisSyncIssue.find_by!(kind: "one_admin")
      assert_equal [ @member.user_id, Date.new(2026, 12, 3), Date.new(2026, 12, 3) ],
        issue.values_at(:user_id, :first_seen_on, :last_seen_on)
      assert_equal [ @admin.user, @member.user ], sole_admin_events.order(:created_at).map { it.notifications.sole.recipient }
    end

    should "tell only the current tenant's admin" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        create(:tenant_user, tenant: other, role: :admin, person: create(:person, tenant: other))
        create(:tenant_user, tenant: other, person: create(:person, tenant: other))
      end

      HrisSyncIssue.check_one_admin

      assert_equal [ @admin.user ], sole_admin_events.flat_map { it.notifications.map(&:recipient) }
      assert_not ActsAsTenant.with_tenant(other) { HrisSyncIssue.exists?(kind: "one_admin") }
    end

    should "still check for a sole admin when the no-admin check fails" do
      reported = []
      admitted = TenantUser.method(:admitted)
      reads = 0
      first_read_fails = -> { (reads += 1) == 1 ? raise("no-admin read failed") : admitted.call }
      TenantUser.stub(:admitted, first_read_fails) do
        Rails.error.stub(:report, ->(error, **) { reported << error.message }) do
          HrisSyncIssue.check_no_admin
        end
      end

      assert_equal [ "no-admin read failed" ], reported
      assert HrisSyncIssue.exists?(kind: "one_admin")
      assert_equal [ @admin.user ], sole_admin_events.sole.notifications.map(&:recipient)
    end

    should "report a failure handled, by tenant id, without failing the caller" do
      reported = []
      TenantUser.stub(:sole_admin, -> { raise "sole-admin read failed" }) do
        Rails.error.stub(:report, ->(error, **options) { reported << [ error.message, options ] }) do
          assert_nil HrisSyncIssue.check_one_admin
        end
      end

      message, options = reported.sole
      assert_equal "sole-admin read failed", message
      assert_equal [ true, { tenant_id: @tenant.id } ], options.values_at(:handled, :context)
    end

    should "refuse a one_admin row that names a unit, and take one that names a login" do
      error = assert_raises(ActiveRecord::CheckViolation) do
        HrisSyncIssue.transaction(requires_new: true) do
          HrisSyncIssue.insert!({ id: SecureRandom.uuid_v7, tenant_id: @tenant.id, kind: "one_admin", provider: "espalia",
                                  unit_id: SecureRandom.uuid_v7, first_seen_on: Date.current, last_seen_on: Date.current })
        end
      end
      assert_match "hris_sync_issues_names_what_its_kind_needs", error.message

      HrisSyncIssue.insert!({ id: SecureRandom.uuid_v7, tenant_id: @tenant.id, kind: "one_admin", provider: "espalia",
                              user_id: @admin.user_id, first_seen_on: Date.current, last_seen_on: Date.current })
      assert HrisSyncIssue.exists?(kind: "one_admin")
    end
  end

  context "leavings_held" do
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

    should "refuse to record or clear outside a tenant" do
      ActsAsTenant.current_tenant = nil

      assert_raises(ActsAsTenant::Errors::NoTenantSet) { record_held }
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
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3)
      record_held(today: Date.new(2026, 12, 3), missing: 4, inactive: 3)

      assert_equal "Since 1 Dec 2026, each HRIS sync has marked nobody as left: 7 of 40 employed people would have left " \
                   "at once (4 missing from HiBob, 3 marked inactive), more than the sync lets go in one run. Anyone who " \
                   "has really left keeps their access until a sync lets the leavings through. Last held on 3 Dec 2026. " \
                   "If this is a real change, contact support.", HrisSyncIssue.leavings_held.leavings_held_message
    end

    should "say every employed person was missing when the provider returned none of them" do
      record_held(today: Date.new(2026, 12, 1), missing: 3, employed: 3)

      assert_equal "Since 1 Dec 2026, each HRIS sync has marked nobody as left: HiBob returned none of the 3 employed " \
                   "people. Anyone who has really left keeps their access until a sync lets the leavings through. Last " \
                   "held on 1 Dec 2026. If this is a real change, contact support.", HrisSyncIssue.leavings_held.leavings_held_message
    end
  end

  should "refuse to remove login_address issues unless named by exactly one of a person or a login" do
    assert_raises(ArgumentError) { HrisSyncIssue.remove_login_rows }
    assert_raises(ArgumentError) { HrisSyncIssue.remove_login_rows(person_id: SecureRandom.uuid, user_id: SecureRandom.uuid) }
  end

  private

  def sole_admin_events = Noticed::Event.where(type: "SoleAdminNotifier")

  def record_held(today: Date.current, would_leave: nil, missing: 7, inactive: 0, employed: 40)
    HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: would_leave || missing + inactive, missing:, inactive:,
                                       employed:, today:)
  end

  def refused(setting, field_id, field = nil) = Hris::StoredFieldCheck::Refused.new(setting:, field_id:, field:)

  def replace(*found, today:, keep_levels: false)
    HrisSyncIssue.replace_refused_fields(provider: "hibob", refused: found, today:, keep_levels:)
  end
end
