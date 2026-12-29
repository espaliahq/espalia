# frozen_string_literal: true

require "test_helper"

class HrisSyncIssueTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
  end

  teardown { ActsAsTenant.current_tenant = nil }

  def unwritten(*person_ids, today: Date.current)
    HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids:, as_seen: HrisSyncIssue.leavings_held_seen, today:)
  end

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

  context "leaving_unwritten" do
    setup do
      @person, @other = create_list(:person, 2, tenant: @tenant)
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
    end

    should "record who wasn't written, in place of who was before, keeping the day each was first seen" do
      unwritten(@person.id, @other.id, today: Date.new(2026, 12, 1))
      unwritten(@other.id, today: Date.new(2026, 12, 3))

      assert_equal [ [ @other.id, Date.new(2026, 12, 1), Date.new(2026, 12, 3) ] ],
        HrisSyncIssue.where(kind: "leaving_unwritten").pluck(:person_id, :first_seen_on, :last_seen_on)
    end

    should "record nothing once the hold reads otherwise than the sync saw it, or is gone" do
      seen = HrisSyncIssue.leavings_held_seen
      travel 1.minute
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 7, inactive: 0, employed: 10, people_digest: "e")
      HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ @person.id ], as_seen: seen)
      assert_not HrisSyncIssue.exists?(kind: "leaving_unwritten")

      HrisSyncIssue.clear_leavings_held
      HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ @person.id ], as_seen: [])
      assert_not HrisSyncIssue.exists?(kind: "leaving_unwritten")
    end

    should "stay when a confirmed sync falls short on the hold, as it still hasn't written them" do
      unwritten(@person.id)

      HrisSyncIssue.leavings_held.stand_shortfall!(SecureRandom.uuid)

      assert_equal [ @person.id ], HrisSyncIssue.where(kind: "leaving_unwritten").pluck(:person_id)
    end

    should "clear with the hold, when the hold is recorded again, and when the person is forgotten" do
      unwritten(@person.id, @other.id)
      HrisSyncIssue.clear_leaving_unwritten(@person.id)
      assert_equal [ @other.id ], HrisSyncIssue.where(kind: "leaving_unwritten").pluck(:person_id)

      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
      assert_not HrisSyncIssue.exists?(kind: "leaving_unwritten")

      unwritten(@other.id)
      HrisSyncIssue.clear_leavings_held
      assert_not HrisSyncIssue.exists?(kind: "leaving_unwritten")
    end

    should "void a confirmation the hold no longer answers before it clears the rows, as a confirmed leaving takes them" do
      create(:hris_leavings_confirmation)
      unwritten(@person.id)
      sql = []
      callback = ->(*, payload) { sql << [ payload[:sql], payload[:binds].map(&:value) ] }

      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 7, inactive: 0, employed: 10, people_digest: "e")
      end

      void = sql.index { |statement, _| statement.start_with?('UPDATE "hris_leavings_confirmations"') }
      clear = sql.index { |statement, binds| statement.start_with?('DELETE FROM "hris_sync_issues"') && binds.include?("leaving_unwritten") }
      assert void && clear && void < clear, sql.map(&:first).join("\n")
    end

    should "clear the rows and keep a confirmation that answers the hold as it is recorded again" do
      hold = HrisSyncIssue.leavings_held
      confirmation = create(:hris_leavings_confirmation, hold_id: hold.id, counts: hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                                         people_digest: hold.held_people_digest)
      unwritten(@person.id)

      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")

      assert confirmation.reload.pending?
      assert_not HrisSyncIssue.exists?(kind: "leaving_unwritten")
    end

    should "list only the people not forgotten" do
      unwritten(@person.id, @other.id)
      @other.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      assert_equal [ @person ], HrisSyncIssue.unwritten_leaving_rows.map(&:person)
    end

    should "refuse a second row for one person, or one naming no person" do
      row = { tenant_id: @tenant.id, provider: "hibob", kind: "leaving_unwritten", first_seen_on: Date.current,
              last_seen_on: Date.current, person_id: @person.id }
      insert = -> { HrisSyncIssue.transaction(requires_new: true) { HrisSyncIssue.insert!(row.merge(id: SecureRandom.uuid_v7)) } }
      insert.()

      assert_raises(ActiveRecord::RecordNotUnique) { insert.() }
      assert_not HrisSyncIssue.new(kind: "leaving_unwritten", provider: "hibob", first_seen_on: Date.current,
                                   last_seen_on: Date.current).valid?
    end
  end

  context "unrecorded_person" do
    setup { @person = create(:person, tenant: @tenant) }

    should "keep one row per person, with the day it was first seen" do
      HrisSyncIssue.record_unrecorded_person(person_id: @person.id, today: Date.new(2026, 11, 1))
      HrisSyncIssue.record_unrecorded_person(person_id: @person.id, today: Date.new(2026, 11, 8))

      assert_equal [ [ @person.id, Date.new(2026, 11, 1), Date.new(2026, 11, 8) ] ],
        HrisSyncIssue.where(kind: "unrecorded_person").pluck(:person_id, :first_seen_on, :last_seen_on)
    end

    should "refuse a second row for one person, and clear the one there is" do
      HrisSyncIssue.record_unrecorded_person(person_id: @person.id)
      row = { tenant_id: @tenant.id, provider: "espalia", kind: "unrecorded_person", person_id: @person.id,
              first_seen_on: Date.current, last_seen_on: Date.current }

      assert_raises(ActiveRecord::RecordNotUnique) { HrisSyncIssue.transaction(requires_new: true) { HrisSyncIssue.insert!(row.merge(id: SecureRandom.uuid_v7)) } }

      HrisSyncIssue.remove_unrecorded_person(@person.id)
      assert_not HrisSyncIssue.exists?(kind: "unrecorded_person")
    end
  end

  context "leaving_date_held" do
    setup { @person = create(:person, tenant: @tenant) }

    should "keep the day it was first seen while the HRIS sends a new early date" do
      record(hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1), today: Date.new(2026, 11, 1))
      record(hris_left_on: Date.new(2026, 8, 20), held_left_on: Date.new(2026, 11, 1), today: Date.new(2026, 11, 8))

      assert_equal [ [ Date.new(2026, 8, 20), Date.new(2026, 11, 1), Date.new(2026, 11, 1), Date.new(2026, 11, 8) ] ],
        HrisSyncIssue.where(kind: "leaving_date_held").pluck(:hris_left_on, :held_left_on, :first_seen_on, :last_seen_on)
    end

    should "list only the people not forgotten, and clear one person's row" do
      other = create(:person, tenant: @tenant)
      record(hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1))
      record(person: other, hris_left_on: Date.new(2026, 4, 30), held_left_on: Date.new(2026, 10, 1))
      other.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      assert_equal [ @person ], HrisSyncIssue.held_leaving_rows.map(&:person)

      HrisSyncIssue.clear_leaving_date_held(@person.id)
      assert_equal [ other.id ], HrisSyncIssue.where(kind: "leaving_date_held").pluck(:person_id)
    end

    should "refuse a row naming no person, a unit or login, a held date the same as the HRIS's, or another kind" do
      row = { tenant_id: @tenant.id, provider: "hibob", kind: "leaving_date_held", first_seen_on: Date.current, last_seen_on: Date.current,
              person_id: @person.id, hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1) }
      insert = ->(change) { HrisSyncIssue.transaction(requires_new: true) { HrisSyncIssue.insert!(row.merge(id: SecureRandom.uuid_v7, **change)) } }
      changes = [ { person_id: nil }, { unit_id: SecureRandom.uuid_v7 }, { user_id: create(:user).id }, { hris_left_on: nil },
                  { held_left_on: Date.new(2026, 8, 15) } ] + %w[unrecorded_person no_admin one_admin].map { { kind: it } }

      changes.each do |change|
        error = assert_raises(ActiveRecord::CheckViolation, change.inspect) { insert.(change) }
        assert_match "hris_sync_issues_names_what_its_kind_needs", error.message
      end
      assert_difference -> { HrisSyncIssue.count } do
        insert.({})
      end
    end

    should "keep a held date earlier than the HRIS's, as one inside a withdrawn return's time back is" do
      record(hris_left_on: Date.new(2026, 6, 15), held_left_on: Date.new(2026, 5, 31), today: Date.new(2026, 9, 1))

      assert_equal [ [ Date.new(2026, 6, 15), Date.new(2026, 5, 31) ] ],
        HrisSyncIssue.where(kind: "leaving_date_held").pluck(:hris_left_on, :held_left_on)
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
      assert_equal %i[tenant_id], sole_admin_events.sole.params.keys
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

    should "leave the notice unsent when its send fails, and send it once on the next check" do
      reported = []
      SoleAdminNotifier.stub(:with, ->(*) { raise "send failed" }) do
        Rails.error.stub(:report, ->(error, **) { reported << error.message }) { HrisSyncIssue.check_one_admin }
      end
      assert_equal [ "send failed" ], reported
      assert_nil HrisSyncIssue.find_by!(kind: "one_admin").notified_at
      assert_empty sole_admin_events

      HrisSyncIssue.check_one_admin
      HrisSyncIssue.check_one_admin

      assert HrisSyncIssue.find_by!(kind: "one_admin").notified_at
      assert_equal [ @admin.user ], sole_admin_events.sole.notifications.map(&:recipient)
    end

    should "queue the notice's delivery once, after the transaction that marks it sent has ended" do
      enqueued = []
      outside = HrisSyncIssue.connection.open_transactions
      mark = -> { HrisSyncIssue.find_by!(kind: "one_admin").notified_at.present? }
      depth = -> { HrisSyncIssue.connection.open_transactions }
      Noticed::EventJob.stub(:perform_later, ->(event) { enqueued << [ event, mark.call, depth.call ] }) do
        HrisSyncIssue.check_one_admin
        HrisSyncIssue.check_one_admin
      end

      assert_equal [ [ sole_admin_events.sole, true, outside ] ], enqueued
      assert_nil HrisSyncIssue.find_by!(kind: "one_admin").notice_event_id
    end

    should "queue a job the queue never took on the next check, once, outside any transaction, and tell no one again" do
      Noticed::EventJob.stub(:perform_later, ->(*) { raise "queue unreachable" }) do
        Rails.error.stub(:report, ->(*, **) { }) { HrisSyncIssue.check_one_admin }
      end
      event = sole_admin_events.sole
      assert_equal event.id, HrisSyncIssue.find_by!(kind: "one_admin").notice_event_id

      enqueued = []
      outside = HrisSyncIssue.connection.open_transactions
      Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << [ queued, HrisSyncIssue.connection.open_transactions ] }) do
        HrisSyncIssue.check_one_admin
        assert_empty enqueued, "a sighting inside the grace leaves the sender's own hand-over to it"

        travel(HrisSyncIssue::HAND_OVER_GRACE + 1.second) do
          HrisSyncIssue.check_one_admin
          HrisSyncIssue.check_one_admin
        end
      end

      assert_equal [ [ event, outside ] ], enqueued
      assert_equal [ @admin.user ], sole_admin_events.sole.notifications.map(&:recipient)
      assert_nil HrisSyncIssue.find_by!(kind: "one_admin").notice_event_id
    end

    should "give a later sighting's hand-over its own grace, so two close sightings queue the job once" do
      today = @tenant.today
      Noticed::EventJob.stub(:perform_later, ->(*) { raise "queue unreachable" }) do
        Rails.error.stub(:report, ->(*, **) { }) { HrisSyncIssue.check_one_admin(today:) }
      end
      event = sole_admin_events.sole

      travel(HrisSyncIssue::HAND_OVER_GRACE + 1.second)
      updated_at = HrisSyncIssue.find_by!(kind: "one_admin").updated_at
      Noticed::EventJob.stub(:perform_later, ->(*) { raise "queue unreachable" }) do
        Rails.error.stub(:report, ->(*, **) { }) { HrisSyncIssue.check_one_admin(today:) }
      end
      assert_equal event.id, HrisSyncIssue.find_by!(kind: "one_admin").notice_event_id
      assert_equal updated_at, HrisSyncIssue.find_by!(kind: "one_admin").updated_at, "a sync reads updated_at to tell a changed hold"

      enqueued = []
      Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) do
        HrisSyncIssue.check_one_admin(today:)
        assert_empty enqueued, "a sighting inside that hand-over's grace leaves it waiting"

        travel(HrisSyncIssue::HAND_OVER_GRACE + 1.second) { HrisSyncIssue.check_one_admin(today:) }
      end

      assert_equal [ event ], enqueued
    end

    context "with the job still waiting" do
      setup do
        Noticed::EventJob.stub(:perform_later, ->(*) { raise "queue unreachable" }) do
          Rails.error.stub(:report, ->(*, **) { }) { HrisSyncIssue.check_one_admin }
        end
        @waiting = sole_admin_events.sole
      end

      should "drop it when a second admin clears the row, so the old admin gets no Slack" do
        @member.update!(role: :admin)
        enqueued = []
        Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) { HrisSyncIssue.check_one_admin }

        assert_empty enqueued
        assert_not HrisSyncIssue.exists?(kind: "one_admin")
        assert Noticed::Event.exists?(@waiting.id), "the notice stays in the inbox it reached"
        assert_not @waiting.notifications.sole.still_sole_admin?
      end

      should "drop it when the row moves to another admin, who gets a notice of their own" do
        @member.update!(role: :admin)
        @admin.update!(role: :member)
        enqueued = []
        Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) { HrisSyncIssue.check_one_admin }

        moved = sole_admin_events.where.not(id: @waiting.id).sole
        assert_equal [ moved ], enqueued
        assert_equal [ @member.user ], moved.notifications.map(&:recipient)
        assert_not @waiting.notifications.sole.still_sole_admin?
        assert moved.notifications.sole.still_sole_admin?
        assert_nil HrisSyncIssue.find_by!(kind: "one_admin").notice_event_id
      end
    end

    should "keep the job waiting when the queue refuses it without raising" do
      reported = []
      Noticed::EventJob.queue_adapter.stub(:enqueue, ->(*) { raise ActiveJob::EnqueueError, "queue refused" }) do
        Rails.error.stub(:report, ->(error, **) { reported << error.message }) { HrisSyncIssue.check_one_admin }
      end

      assert_equal [ "queue refused" ], reported
      assert_equal sole_admin_events.sole.id, HrisSyncIssue.find_by!(kind: "one_admin").notice_event_id
    end

    should "wait on an erasure before locking the row, as an erasure takes its lock before writing the row" do
      sql = []
      ActiveSupport::Notifications.subscribed(->(*, payload) { sql << payload[:sql] }, "sql.active_record") do
        HrisSyncIssue.check_one_admin
      end

      key = OrgGraph::PeopleCutover.lock_key(@tenant).to_s
      row = sql.index { it.start_with?('SELECT "hris_sync_issues".') && it.include?("FOR UPDATE") }
      assert row, sql.join("\n")
      opened = sql[0...row].rindex { it == "BEGIN" || it.start_with?("SAVEPOINT") }
      assert sql[opened...row].any? { it.include?("pg_advisory_xact_lock_shared(#{key})") }, sql.join("\n")
    end

    should "send nothing for a row whose notice already went" do
      HrisSyncIssue.insert!({ id: SecureRandom.uuid_v7, tenant_id: @tenant.id, kind: "one_admin", provider: "espalia",
                              user_id: @admin.user_id, first_seen_on: Date.current, last_seen_on: Date.current,
                              notified_at: 1.day.ago })

      HrisSyncIssue.check_one_admin

      assert_empty sole_admin_events
    end

    should "tell the admin a row names once, when its mark is for another login" do
      other = create(:user)
      HrisSyncIssue.insert!({ id: SecureRandom.uuid_v7, tenant_id: @tenant.id, kind: "one_admin", provider: "espalia",
                              user_id: @admin.user_id, first_seen_on: Date.current, last_seen_on: Date.current,
                              notified_at: 1.day.ago, notified_user_id: other.id })

      HrisSyncIssue.check_one_admin
      HrisSyncIssue.check_one_admin

      assert_equal [ @admin.user ], sole_admin_events.sole.notifications.map(&:recipient)
      assert_equal @admin.user_id, HrisSyncIssue.find_by!(kind: "one_admin").notified_user_id
    end

    should "keep the mark's login as the row keeps its own, when that login's identity is cleared" do
      HrisSyncIssue.check_one_admin
      @admin.user.clear_identity!

      issue = HrisSyncIssue.find_by!(kind: "one_admin")
      assert_equal [ @admin.user_id, @admin.user_id ], issue.values_at(:user_id, :notified_user_id)
      HrisSyncIssue.check_one_admin
      assert_equal 1, sole_admin_events.count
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

    should "tell the admins once per hold, and again on the next sync when the send failed" do
      admin = create(:tenant_user, tenant: @tenant, role: :admin)
      told = -> { admin.user.notifications.joins(:event).where(noticed_events: { type: "HrisLeavingsHeldNotifier" }).count }
      reported = []
      HrisLeavingsHeldNotifier.stub(:notify, ->(*, **) { raise "send failed" }) do
        Rails.error.stub(:report, ->(error, **) { reported << error.message }) { record_held }
      end
      assert_equal [ "send failed" ], reported
      assert_nil HrisSyncIssue.leavings_held.notified_at
      assert_equal 0, told.call

      record_held
      record_held

      assert HrisSyncIssue.leavings_held.notified_at
      assert_equal 1, told.call
    end

    should "queue a held notice's job the queue never took on the next sync, once" do
      create(:tenant_user, tenant: @tenant, role: :admin)
      Noticed::EventJob.stub(:perform_later, ->(*) { raise "queue unreachable" }) do
        Rails.error.stub(:report, ->(*, **) { }) { record_held }
      end
      event = Noticed::Event.find_by!(type: "HrisLeavingsHeldNotifier")
      assert_equal event.id, HrisSyncIssue.leavings_held.notice_event_id

      enqueued = []
      Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) do
        travel(HrisSyncIssue::HAND_OVER_GRACE + 1.second) do
          record_held
          record_held
        end
      end

      assert_equal [ event ], enqueued
      assert_equal [ event ], Noticed::Event.where(type: "HrisLeavingsHeldNotifier").to_a, "a job the queue already holds still finds its event"
      assert_nil HrisSyncIssue.leavings_held.notice_event_id
    end

    context "handed over late" do
      setup do
        @kept = create(:tenant_user, tenant: @tenant, role: :admin)
        @removed = create(:tenant_user, tenant: @tenant, role: :admin)
        Noticed::EventJob.stub(:perform_later, ->(*) { raise "queue unreachable" }) do
          Rails.error.stub(:report, ->(*, **) { }) { record_held(missing: 7) }
        end
        @first = Noticed::Event.find_by!(type: "HrisLeavingsHeldNotifier")
        @removed.update!(role: :member)
        @added = create(:tenant_user, tenant: @tenant, role: :admin)
      end

      should "send the hold as it stands to its admins as they are, so the inbox and Slack agree and no removed admin hears more" do
        enqueued = []
        Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) do
          travel(HrisSyncIssue::HAND_OVER_GRACE + 1.second) { record_held(missing: 9) }
        end

        late = enqueued.sole
        assert_equal @first.id, late.id
        assert_equal 9, late.reload.params[:counts]["missing"]
        assert_equal 2, late.notifications_count
        assert_equal [ @kept.user, @added.user ].sort_by(&:id), late.notifications.map(&:recipient).sort_by(&:id)
        assert_empty @removed.user.notifications.joins(:event).where(noticed_events: { type: "HrisLeavingsHeldNotifier" })

        sentence = HrisSyncIssue.leavings_held.held_counts_sentence
        late.notifications.each do |notification|
          assert_includes notification.inbox_body, sentence
          assert_includes notification.slack_body, sentence
          assert notification.still_held? && notification.still_admin?
        end
        assert_nil HrisSyncIssue.leavings_held.notice_event_id
      end

      should "keep a read entry read when the counts change, so its reader gets no Slack for it" do
        read = @first.notifications.find_by!(recipient: @kept.user)
        read.mark_as_read!
        read_at = read.reload.read_at

        Noticed::EventJob.stub(:perform_later, ->(*) { raise "queue unreachable" }) do
          Rails.error.stub(:report, ->(*, **) { }) do
            travel(HrisSyncIssue::HAND_OVER_GRACE + 1.second) { record_held(missing: 9) }
            travel(2 * (HrisSyncIssue::HAND_OVER_GRACE + 1.second)) { record_held(missing: 11) }
          end
        end

        kept = @first.reload.notifications.find_by!(recipient: @kept.user)
        assert_equal read.id, kept.id
        assert_equal read_at, kept.read_at, "later sightings while the queue is down never bring it back unread"
        assert_includes kept.inbox_body, HrisSyncIssue.leavings_held.held_counts_sentence, "its text follows the hold"
        assert_not kept.escalate_external?(:slack)
        assert_nil @first.notifications.find_by!(recipient: @added.user).read_at
      end

      should "build no second notice when the queue took the job while a later sighting waited for the lock" do
        stale = HrisSyncIssue.leavings_held
        HrisSyncIssue.where(id: stale.id).update_all(notice_event_id: nil)
        enqueued = []
        Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) do
          travel(HrisSyncIssue::HAND_OVER_GRACE + 1.second) { HrisSyncIssue.send(:send_notice, stale) }
        end

        assert_equal stale.notice_event_id, @first.id, "the sighting read the row before the hand-over cleared it"
        assert_empty enqueued
        assert_equal [ @first ], Noticed::Event.where(type: "HrisLeavingsHeldNotifier").to_a
      end

      should "drop the waiting job when the hold clears, so no Slack goes out for a hold that is gone" do
        enqueued = []
        Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) { HrisSyncIssue.clear_leavings_held }

        assert_empty enqueued
        assert_not HrisSyncIssue.exists?(kind: "leavings_held")
        assert Noticed::Event.exists?(@first.id), "the notice stays in the inbox it reached"
        @first.notifications.each { assert_not it.still_held? }
      end

      should "queue nothing when the clear rolls back" do
        enqueued = []
        Noticed::EventJob.stub(:perform_later, ->(queued) { enqueued << queued }) do
          HrisSyncIssue.transaction do
            HrisSyncIssue.clear_leavings_held
            raise ActiveRecord::Rollback
          end
        end

        assert_empty enqueued
        assert_equal @first.id, HrisSyncIssue.leavings_held.notice_event_id
      end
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

    should "still offer the remedy while the pending confirmation was given under another HRIS account" do
      record_held(today: Date.new(2026, 12, 1), missing: 4, inactive: 3, people_digest: "e" * 64)
      confirmation, = HrisLeavingsConfirmation.confirm!(HrisSyncIssue.leavings_held, user_id: create(:user).id)

      confirmation.update_columns(connection_digest: nil)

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

  def sole_admin_events = Noticed::Event.where(type: "SoleAdminNotifier")

  def record_held(today: Date.current, would_leave: nil, missing: 7, inactive: 0, employed: 40, **marks)
    HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: would_leave || missing + inactive, missing:, inactive:,
                                       employed:, today:, **marks)
  end

  def refused(setting, field_id, field = nil) = Hris::StoredFieldCheck::Refused.new(setting:, field_id:, field:)

  def replace(*found, today:, keep_levels: false)
    HrisSyncIssue.replace_refused_fields(provider: "hibob", refused: found, today:, keep_levels:)
  end
  def record(person: @person, today: Date.current, **dates)
    HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: "hibob", today:, **dates)
  end
end
