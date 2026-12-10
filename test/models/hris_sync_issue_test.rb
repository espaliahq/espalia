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

  should "refuse to remove login_address issues unless named by exactly one of a person or a login" do
    assert_raises(ArgumentError) { HrisSyncIssue.remove_login_rows }
    assert_raises(ArgumentError) { HrisSyncIssue.remove_login_rows(person_id: SecureRandom.uuid, user_id: SecureRandom.uuid) }
  end
end
