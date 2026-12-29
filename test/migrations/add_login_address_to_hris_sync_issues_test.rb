# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261130210143_add_login_address_to_hris_sync_issues")
require Rails.root.join("db/migrate/20261203020459_allow_no_admin_hris_sync_issues")
require Rails.root.join("db/migrate/20261221231217_allow_one_admin_hris_sync_issues")
require Rails.root.join("db/migrate/20261222075258_allow_leaving_date_held_hris_sync_issues")
require Rails.root.join("db/migrate/20261228064708_allow_leaving_unwritten_hris_sync_issues")
require Rails.root.join("db/migrate/20261228203202_allow_earlier_held_leaving_hris_sync_issues")
require Rails.root.join("db/migrate/20261229033714_one_unrecorded_person_hris_sync_issue_per_person")

class AddLoginAddressToHrisSyncIssuesTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  teardown do
    migrate(:up) unless HrisSyncIssue.connection.column_exists?(:hris_sync_issues, :user_id)
    unless HrisSyncIssue.connection.check_constraint_exists?(:hris_sync_issues, name: AllowNoAdminHrisSyncIssues::NEW)
      ActiveRecord::Migration.suppress_messages { AllowNoAdminHrisSyncIssues.new.migrate(:up) }
    end
    unless HrisSyncIssue.connection.index_name_exists?(:hris_sync_issues, "index_hris_sync_issues_one_one_admin_per_tenant")
      ActiveRecord::Migration.suppress_messages { AllowOneAdminHrisSyncIssues.new.migrate(:up) }
    end
    unless HrisSyncIssue.connection.index_name_exists?(:hris_sync_issues, AllowLeavingDateHeldHrisSyncIssues::INDEX)
      ActiveRecord::Migration.suppress_messages { AllowLeavingDateHeldHrisSyncIssues.new.migrate(:up) }
    end
    unless HrisSyncIssue.connection.index_name_exists?(:hris_sync_issues, AllowLeavingUnwrittenHrisSyncIssues::INDEX)
      ActiveRecord::Migration.suppress_messages { AllowLeavingUnwrittenHrisSyncIssues.new.migrate(:up) }
    end
    unless AllowEarlierHeldLeavingHrisSyncIssues.applied?(HrisSyncIssue.connection)
      ActiveRecord::Migration.suppress_messages { AllowEarlierHeldLeavingHrisSyncIssues.new.migrate(:up) }
    end
    unless HrisSyncIssue.connection.index_name_exists?(:hris_sync_issues, OneUnrecordedPersonHrisSyncIssuePerPerson::INDEX)
      ActiveRecord::Migration.suppress_messages { OneUnrecordedPersonHrisSyncIssuePerPerson.new.migrate(:up) }
    end
    HrisSyncIssue.reset_column_information
    # Moving a column breaks the plans other pooled connections prepared before.
    HrisSyncIssue.connection_pool.connections.each(&:clear_cache!)
    HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all if @tenant
    TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all if @tenant
    @tenant&.delete
  end

  should "roll back while login_address rows exist, keeping the unit rows" do
    @tenant = create(:tenant)
    unit_id = SecureRandom.uuid
    insert_issue(kind: "in_structure", unit_id:)
    insert_issue(kind: "login_address", user_id: SecureRandom.uuid, person_id: SecureRandom.uuid)

    migrate(:down)

    connection = HrisSyncIssue.connection
    assert_equal [ unit_id ], connection.select_values("SELECT unit_id FROM hris_sync_issues WHERE tenant_id = #{connection.quote(@tenant.id)}")
    assert_not connection.column_exists?(:hris_sync_issues, :user_id)
    assert_not connection.columns(:hris_sync_issues).find { it.name == "unit_id" }.null
  end

  private

  def insert_issue(**attributes)
    row = { id: SecureRandom.uuid, tenant_id: @tenant.id, provider: "hibob", first_seen_on: Date.current,
            last_seen_on: Date.current, created_at: Time.current, updated_at: Time.current, **attributes }
    HrisSyncIssue.unscoped.insert_all!([ row ])
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages do
      # Each later migration that rewrites the check constraint steps back here
      # and forward in teardown, or the tests after this one meet an old constraint.
      # So does each that indexes person_id, which dropping the column takes with it.
      if direction == :down
        AllowLeavingUnwrittenHrisSyncIssues.new.migrate(:down)
        AllowLeavingDateHeldHrisSyncIssues.new.migrate(:down)
        AllowOneAdminHrisSyncIssues.new.migrate(:down)
        AllowNoAdminHrisSyncIssues.new.migrate(:down)
      end
      AddLoginAddressToHrisSyncIssues.new.migrate(direction)
    end
  end
end
