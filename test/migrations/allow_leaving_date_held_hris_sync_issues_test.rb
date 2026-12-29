# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261222075258_allow_leaving_date_held_hris_sync_issues")
require Rails.root.join("db/migrate/20261228203202_allow_earlier_held_leaving_hris_sync_issues")

class AllowLeavingDateHeldHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :hris_left_on)
    unless AllowEarlierHeldLeavingHrisSyncIssues.applied?(HrisSyncIssue.connection)
      ActiveRecord::Migration.suppress_messages { AllowEarlierHeldLeavingHrisSyncIssues.new.migrate(:up) }
    end
    HrisSyncIssue.reset_column_information
    # Moving a column breaks the plans other pooled connections prepared before.
    HrisSyncIssue.connection_pool.connections.each(&:clear_cache!)
    if @tenant
      HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all
      Person.unscoped.where(tenant_id: @tenant.id).delete_all
      TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
      @tenant.delete
    end
  end

  should "roll back by deleting the held leavings alone, and take them again once rolled forward" do
    @tenant = create(:tenant)
    person = create(:person, tenant: @tenant)
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                             held_left_on: Date.new(2026, 11, 1), today: Date.new(2026, 11, 1))
      HrisSyncIssue.record_unrecorded_person(person_id: person.id, today: Date.new(2026, 11, 1))
    end

    migrate(:down)
    assert_equal [ "unrecorded_person" ], HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).pluck(:kind)

    migrate(:up)
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                             held_left_on: Date.new(2026, 11, 1), today: Date.new(2026, 11, 2))
    end
    assert_equal %w[leaving_date_held unrecorded_person], HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).order(:kind).pluck(:kind)
  end

  private

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AllowLeavingDateHeldHrisSyncIssues.new.migrate(direction) }
    HrisSyncIssue.reset_column_information
  end
end
