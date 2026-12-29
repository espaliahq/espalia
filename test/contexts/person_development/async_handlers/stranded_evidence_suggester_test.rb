# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/placement_suggestion_fixture"

class PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggesterTest < ActiveJob::TestCase
  include PlacementSuggestionFixture

  setup do
    build_placement_fixture
    @item = record_peer_feedback(placed_on: @ownership)
    clear_enqueued_jobs
    Rails.cache.clear
  end

  teardown { ActsAsTenant.current_tenant = nil }

  def migrate(person: @alex, mapping_type: "archived", to: nil)
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.migrate_framework_version(person.id, @framework_id, 1, 2,
        [ { from_stable_id: @ownership.stable_id, to_stable_id: to&.stable_id,
            mapping_type: mapping_type, requires_reassessment: false } ])
    end
    Rails.configuration.event_store.read.of_type(PersonDevelopment::Events::FrameworkVersionMigrated).backward.first
  end

  def handle(event) = PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggester.new.perform(event)

  should "ask where feedback a publish stranded belongs now" do
    event = migrate
    assert_enqueued_with(job: Evidence::SuggestPlacementsJob, args: [ @item.id ]) { handle(event) }
  end

  should "be enqueued after the publish commits, never run inside it" do
    assert_enqueued_with(job: PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggester) { migrate }
    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob)
  end

  should "leave a pending suggestion, and ask once when the same publish is handled twice" do
    event = migrate
    handle(event)
    Rails.cache.delete("evidence-suggestions:requested:#{@item.id}")
    with_fake_suggestion_model(proposals: [ proposal(@collaboration) ]) do
      perform_enqueued_jobs(only: Evidence::SuggestPlacementsJob)
    end
    clear_enqueued_jobs
    ActsAsTenant.with_tenant(@tenant) do
      assert_equal [ [ @collaboration.stable_id, "pending" ] ],
        EvidencePlacementSuggestion.for_evidence(@item.id).pluck(:capability_stable_id, :status)
    end

    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob) { handle(event) }
  end

  should "ask about feedback that held a suggestion and an answer from before the publish" do
    Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) do
      mentoring = ActsAsTenant.with_tenant(@tenant) { bound_capability(@ownership.category, "Mentoring", "Grows others.", (2..4)) }
      with_fake_suggestion_model(proposals: [ proposal(@collaboration) ]) { Evidence::SuggestPlacementsJob.perform_now(@item.id) }
      before = ActsAsTenant.with_tenant(@tenant) { EvidencePlacementSuggestion.for_evidence(@item.id).sole }
      assert Rails.cache.exist?(Evidence::SuggestPlacementsJob.answered_key(@item.id))

      travel 1.minute
      event = migrate
      assert_enqueued_with(job: Evidence::SuggestPlacementsJob, args: [ @item.id ]) { handle(event) }

      with_fake_suggestion_model(proposals: [ proposal(mentoring) ]) do
        perform_enqueued_jobs(only: Evidence::SuggestPlacementsJob)
      end
      clear_enqueued_jobs
      ActsAsTenant.with_tenant(@tenant) do
        assert_not_equal "pending", before.reload.status, "the run replaces what was asked before the publish"
        assert_equal [ mentoring.stable_id ], EvidencePlacementSuggestion.for_evidence(@item.id).where(status: "pending").pluck(:capability_stable_id)
      end
      Rails.cache.delete("evidence-suggestions:requested:#{@item.id}")
      assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob) { handle(event) }
    end
  end

  should "still ask about the rest when the queue refuses one" do
    other = record_peer_feedback(content: "Alex owned the rollback.", placed_on: @ownership)
    event = migrate
    asked = []
    refuse_first = lambda do |id, wait:|
      asked << id
      raise ActiveJob::EnqueueError, "queue down" if asked.one?

      :enqueued
    end

    Evidence::SuggestPlacementsJob.stub(:request_run, refuse_first) do
      assert_error_reported(ActiveJob::EnqueueError) { handle(event) }
    end
    assert_equal [ @item.id, other.id ].sort, asked.sort
  end

  should "leave feedback still placed elsewhere alone" do
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.add_evidence_link(@alex.id, @framework_id, @item.id,
        capability_stable_id: @collaboration.stable_id, level_ordinal: 3, linked_by_id: @morgan.id, valence: "demonstrated")
    end
    event = migrate
    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob) { handle(event) }
  end

  should "leave a split capability's feedback alone" do
    event = migrate(mapping_type: "split", to: @collaboration)
    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob) { handle(event) }
  end

  should "leave a workspace with suggestions off alone" do
    event = migrate
    switch_suggestions(@tenant, false)
    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob) { handle(event) }
  end

  should "leave a forgotten person's feedback alone" do
    event = migrate
    ActsAsTenant.with_tenant(@tenant) { @alex.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil) }
    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob) { handle(event) }
  end

  should "spread runs twenty to a minute across the publish" do
    event = migrate
    stub_const_per_minute(1) do
      Rails.stub(:cache, ActiveSupport::Cache::MemoryStore.new) { spread_two(event) }
    end
  end

  def spread_two(event)
    second = record_peer_feedback(content: "Alex also chased the vendor until the fix shipped.", placed_on: @ownership)
    ActsAsTenant.with_tenant(@tenant) do
      EvidenceLink.where(evidence_id: second.id).update_all(link_status: "removed", removal_reason: "framework_migration_archived")
    end
    handle(event)
    waits = enqueued_jobs.select { it[:job] == Evidence::SuggestPlacementsJob }.map { it[:at] }
    assert_equal 2, waits.size
    assert_in_delta 60, waits.last - waits.first, 5
  end

  def stub_const_per_minute(value, &)
    klass = PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggester
    original = klass::PER_MINUTE
    klass.send(:remove_const, :PER_MINUTE)
    klass.const_set(:PER_MINUTE, value)
    yield
  ensure
    klass.send(:remove_const, :PER_MINUTE)
    klass.const_set(:PER_MINUTE, original)
  end
end
