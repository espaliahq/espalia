# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261228064708_allow_leaving_unwritten_hris_sync_issues")

class AllowLeavingUnwrittenHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  INDEX = AllowLeavingUnwrittenHrisSyncIssues::INDEX

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.index_name_exists?(:hris_sync_issues, INDEX)
    if @tenant
      HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all
      Person.unscoped.where(tenant_id: @tenant.id).delete_all
      TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
      @tenant.delete
    end
  end

  should "roll back by deleting the unwritten leavings alone, and take them again once rolled forward" do
    @tenant = create(:tenant)
    person = create(:person, tenant: @tenant)
    record = lambda do
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ person.id ], as_seen: HrisSyncIssue.leavings_held_seen)
      end
    end
    HrisSyncIssue.create!(tenant: @tenant, kind: "leavings_held", provider: "hibob", first_seen_on: Date.current, last_seen_on: Date.current,
                          counts: { "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 })
    record.()

    migrate(:down)
    assert_equal [ "leavings_held" ], HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).pluck(:kind)

    migrate(:up)
    record.()
    assert_equal %w[leaving_unwritten leavings_held], HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).order(:kind).pluck(:kind)
  end

  private

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AllowLeavingUnwrittenHrisSyncIssues.new.migrate(direction) }
  end
end
