# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261228175851_allow_return_held_hris_sync_issues")

class AllowReturnHeldHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :hris_returned_on)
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

  should "roll back by deleting the held returns alone, and take them again once rolled forward" do
    @tenant = create(:tenant)
    person = create(:person, tenant: @tenant)
    hold = lambda do |today|
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_return_held(person_id: person.id, provider: "hibob", hris_returned_on: Date.new(2026, 11, 5),
                                         held_left_on: Date.new(2026, 11, 20), today:)
      end
    end
    hold.(Date.new(2026, 11, 5))
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                             held_left_on: Date.new(2026, 11, 1), today: Date.new(2026, 11, 1))
    end

    migrate(:down)
    assert_equal [ "leaving_date_held" ], HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).pluck(:kind)

    migrate(:up)
    hold.(Date.new(2026, 11, 6))
    assert_equal %w[leaving_date_held return_held], HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).order(:kind).pluck(:kind)
  end

  private

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AllowReturnHeldHrisSyncIssues.new.migrate(direction) }
    HrisSyncIssue.reset_column_information
  end
end
