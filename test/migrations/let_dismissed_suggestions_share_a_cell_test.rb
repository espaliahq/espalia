# frozen_string_literal: true

require "test_helper"
require Rails.root.join("db/migrate/20261229124512_let_dismissed_suggestions_share_a_cell")

class LetDismissedSuggestionsShareACellTest < ActiveSupport::TestCase
  self.use_transactional_tests = false
  include SchemaStepBack

  setup do
    @tenant = create(:tenant)
    @evidence_id = SecureRandom.uuid_v7
    @dismissed_cell = SecureRandom.uuid_v7
    @open_cell = SecureRandom.uuid_v7
  end

  teardown do
    migrate(:up)
    EvidencePlacementSuggestion.connection.schema_cache.clear!
    EvidencePlacementSuggestion.unscoped.where(tenant_id: @tenant.id).delete_all
    TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
    @tenant.delete
  end

  should "keep the rows there are and let a second dismissal share a cell" do
    migrate(:down)
    dismissed = insert_suggestion(@dismissed_cell, status: "dismissed", decided_at: 2.hours.ago)
    pending = insert_suggestion(@open_cell)

    migrate(:up)
    migrate(:up)

    assert_equal [ dismissed, pending ].sort, rows.map(&:first).sort
    assert_nothing_raised { insert_suggestion(@dismissed_cell, status: "dismissed", decided_at: 1.hour.ago) }
    assert_raises(ActiveRecord::RecordNotUnique) { insert_suggestion(@open_cell) }
    assert_includes index_names, LetDismissedSuggestionsShareACell::LOOKUP_INDEX
  end

  should "roll back to one row a cell, keeping the earliest dismissal" do
    earliest = insert_suggestion(@dismissed_cell, status: "dismissed", decided_at: 2.hours.ago)
    insert_suggestion(@dismissed_cell, status: "dismissed", decided_at: 1.hour.ago)
    pending = insert_suggestion(@open_cell)

    migrate(:down)
    migrate(:down)

    assert_equal [ earliest, pending ].sort, rows.map(&:first).sort
    assert_raises(ActiveRecord::RecordNotUnique) { insert_suggestion(@dismissed_cell, status: "dismissed", decided_at: Time.current) }
  end

  should "roll back a shared cell whose dismissal has no time" do
    dated = insert_suggestion(@dismissed_cell, status: "dismissed", decided_at: 2.hours.ago)
    insert_suggestion(@dismissed_cell, status: "dismissed")

    migrate(:down)

    assert_equal [ dated ], rows.map(&:first)
  end

  private

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { LetDismissedSuggestionsShareACell.new.migrate(direction) }
  end

  def insert_suggestion(capability_stable_id, status: "pending", decided_at: nil)
    id = SecureRandom.uuid_v7
    EvidencePlacementSuggestion.unscoped.insert_all!([ {
      id:, tenant_id: @tenant.id, evidence_id: @evidence_id, person_id: SecureRandom.uuid_v7, framework_id: SecureRandom.uuid_v7,
      capability_stable_id:, level_ordinal: 3, valence: "demonstrated", confidence: 0.8, status:, decided_at:,
      model: "test-model", prompt_version: "v1", provider: "anthropic", generated_at: Time.current,
      created_at: Time.current, updated_at: Time.current
    } ])
    id
  end

  def index_names = EvidencePlacementSuggestion.connection.indexes(:evidence_placement_suggestions).map(&:name)

  def rows = EvidencePlacementSuggestion.unscoped.where(tenant_id: @tenant.id).pluck(:id, :status)
end
