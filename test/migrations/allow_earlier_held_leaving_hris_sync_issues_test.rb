# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261228203202_allow_earlier_held_leaving_hris_sync_issues")

class AllowEarlierHeldLeavingHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless AllowEarlierHeldLeavingHrisSyncIssues.applied?(HrisSyncIssue.connection)
    if @tenant
      HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all
      Person.unscoped.where(tenant_id: @tenant.id).delete_all
      TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
      @tenant.delete
    end
  end

  setup do
    @tenant = create(:tenant)
    @person = create(:person, tenant: @tenant)
  end

  should "refuse to roll back while a row holds an earlier date, deleting none, and roll back once it is gone" do
    record(held_left_on: Date.new(2026, 5, 31))

    assert_raises(ActiveRecord::StatementInvalid) { migrate(:down) }
    assert AllowEarlierHeldLeavingHrisSyncIssues.applied?(HrisSyncIssue.connection)
    assert_equal 1, HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).count

    HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all
    migrate(:down)
    assert_raises(ActiveRecord::CheckViolation) { record(held_left_on: Date.new(2026, 5, 31)) }
    record(held_left_on: Date.new(2026, 11, 1))
  end

  should "keep a later held date through a roll back and forward" do
    record(held_left_on: Date.new(2026, 11, 1))

    migrate(:down)
    migrate(:up)

    assert_equal [ Date.new(2026, 11, 1) ], HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).pluck(:held_left_on)
  end

  private

  def record(held_left_on:)
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leaving_date_held(person_id: @person.id, provider: "hibob", hris_left_on: Date.new(2026, 6, 15),
                                             held_left_on:, today: Date.new(2026, 9, 1))
    end
  end

  # In a transaction, as the migrator runs it, so a refused roll back keeps the check.
  def migrate(direction)
    ActiveRecord::Migration.suppress_messages do
      HrisSyncIssue.transaction { AllowEarlierHeldLeavingHrisSyncIssues.new.migrate(direction) }
    end
  end
end
