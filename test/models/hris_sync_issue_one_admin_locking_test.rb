# frozen_string_literal: true

require "test_helper"

# Two connections at once, so each must see the other's committed rows.
class HrisSyncIssueOneAdminLockingTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @member = create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant))
    end
    ActsAsTenant.current_tenant = @tenant
  end

  teardown do
    ActsAsTenant.current_tenant = nil
    purge(@tenant) unless @writers_unconfirmed
  end

  should "tell the sole admin once when two checks cross" do
    outcomes = race(first: -> { HrisSyncIssue.check_no_admin }, second: -> { HrisSyncIssue.check_no_admin })

    assert_equal %i[committed committed], outcomes
    assert_equal 1, HrisSyncIssue.where(kind: "one_admin").count
    assert_equal [ @admin.user_id ], sole_admin_recipients
  end

  should "make a sync's check wait on a promotion's grants lock, leaving no row once both commit" do
    outcomes = race(first: -> { AccountGrants::CommandHandler.new.set_role(@member, :admin) },
                    second: -> { HrisSyncIssue.check_no_admin })

    assert_equal %i[committed committed], outcomes
    assert_equal %w[admin admin], TenantUser.where(id: [ @admin.id, @member.id ]).pluck(:role)
    assert_not HrisSyncIssue.exists?(kind: "one_admin")
    assert_empty sole_admin_recipients
  end

  should "not block a check called in a transaction that already holds the grants lock" do
    reported = []
    Rails.error.stub(:report, ->(error, **) { reported << error }) do
      HrisSyncIssue.transaction do
        HrisSyncIssue.connection.execute("SET LOCAL lock_timeout = '1s'")
        AccountGrants::Repository.new.hold
        HrisSyncIssue.check_no_admin
      end
    end

    assert_empty reported
    assert_equal [ @admin.user_id ], sole_admin_recipients
  end

  private

  def sole_admin_recipients
    events = Noticed::Event.where(type: "SoleAdminNotifier").where("params->>'tenant_id' = ?", @tenant.id)
    Noticed::Notification.where(event_id: events.select(:id)).pluck(:recipient_id)
  end
end
