# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261229033714_one_unrecorded_person_hris_sync_issue_per_person")

class OneUnrecordedPersonHrisSyncIssuePerPersonTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  setup do
    @tenant = create(:tenant)
    @other_tenant = create(:tenant)
  end

  teardown do
    migrate(:up)
    # The model's upsert finds its index through the schema cache, which saw it dropped.
    HrisSyncIssue.connection.schema_cache.clear!
    HrisSyncIssue.unscoped.where(tenant_id: [ @tenant.id, @other_tenant.id ]).delete_all
    TenantSettingChange.unscoped.where(tenant_id: [ @tenant.id, @other_tenant.id ]).delete_all
    @tenant.delete
    @other_tenant.delete
  end

  should "merge each person's rows into the oldest, then hold one per person" do
    migrate(:down)
    person_id = SecureRandom.uuid_v7
    other_id = SecureRandom.uuid_v7
    kept = insert_issue(person_id:, first_seen_on: Date.new(2026, 11, 3), last_seen_on: Date.new(2026, 11, 4), created_at: 2.hours.ago)
    insert_issue(person_id:, first_seen_on: Date.new(2026, 11, 1), last_seen_on: Date.new(2026, 11, 2), created_at: 1.hour.ago)
    insert_issue(person_id:, first_seen_on: Date.new(2026, 11, 5), last_seen_on: Date.new(2026, 11, 9), created_at: 1.minute.ago)
    alone = insert_issue(person_id: other_id, first_seen_on: Date.new(2026, 10, 1), last_seen_on: Date.new(2026, 10, 2))
    elsewhere = insert_issue(tenant: @other_tenant, person_id:, first_seen_on: Date.new(2026, 9, 1), last_seen_on: Date.new(2026, 9, 2))

    migrate(:up)
    migrate(:up)

    assert_equal [ [ kept, person_id, Date.new(2026, 11, 1), Date.new(2026, 11, 9) ],
                   [ alone, other_id, Date.new(2026, 10, 1), Date.new(2026, 10, 2) ] ].sort,
                 rows(@tenant).sort
    assert_equal [ [ elsewhere, person_id, Date.new(2026, 9, 1), Date.new(2026, 9, 2) ] ], rows(@other_tenant)
    assert_raises(ActiveRecord::RecordNotUnique) { insert_issue(person_id:) }
  end

  should "roll back to allow a second row, keeping the rows there are" do
    person_id = SecureRandom.uuid_v7
    kept = insert_issue(person_id:)

    migrate(:down)
    migrate(:down)

    assert_equal [ kept ], rows(@tenant).map(&:first)
    assert_nothing_raised { insert_issue(person_id:) }
    HrisSyncIssue.unscoped.where(tenant_id: @tenant.id).delete_all
  end

  private

  def insert_issue(tenant: @tenant, **attributes)
    id = SecureRandom.uuid_v7
    HrisSyncIssue.unscoped.insert_all!([ { id:, tenant_id: tenant.id, provider: "espalia", kind: "unrecorded_person",
                                           first_seen_on: Date.current, last_seen_on: Date.current, created_at: Time.current,
                                           updated_at: Time.current, **attributes } ])
    id
  end

  def rows(tenant)
    HrisSyncIssue.unscoped.where(tenant_id: tenant.id, kind: "unrecorded_person").pluck(:id, :person_id, :first_seen_on, :last_seen_on)
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { OneUnrecordedPersonHrisSyncIssuePerPerson.new.migrate(direction) }
  end
end
