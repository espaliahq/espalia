# frozen_string_literal: true

require "test_helper"
require "rake"
require_relative "../support/placement_suggestion_fixture"

# evidence:suggestions:backfill_stranded — a dry run unless CONFIRM=1.
class EvidenceSuggestionsBackfillStrandedTaskTest < ActiveJob::TestCase
  include PlacementSuggestionFixture

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task["evidence:suggestions:backfill_stranded"].reenable
    build_placement_fixture
    @stranded = record_peer_feedback(placed_on: @ownership)
    @placed = record_peer_feedback(content: "Alex paired with the new joiner all week.", placed_on: @collaboration)
    @never_placed = record_peer_feedback(content: "Alex ran a calm retro.")
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.migrate_framework_version(@alex.id, @framework_id, 1, 2,
        [ { from_stable_id: @ownership.stable_id, to_stable_id: nil, mapping_type: "archived", requires_reassessment: false } ])
    end
    clear_enqueued_jobs
  end

  teardown do
    ActsAsTenant.current_tenant = nil
    ENV.delete("CONFIRM")
  end

  def run_task
    Evidence::SuggestionModel.stub(:configured?, true) do
      capture_io { Rake::Task["evidence:suggestions:backfill_stranded"].invoke }.first
    end
  end

  should "count only stranded feedback and enqueue nothing by default" do
    output = run_task

    assert_includes output, "#{@tenant.slug}: 1"
    assert_includes output, "Dry run: 1 stranded feedback items would get suggestions"
    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob)
  end

  should "enqueue one run for the stranded item with CONFIRM=1" do
    ENV["CONFIRM"] = "1"
    output = run_task

    assert_includes output, "Enqueued 1 suggestion runs for stranded feedback"
    assert_enqueued_with(job: Evidence::SuggestPlacementsJob, args: [ @stranded.id ])
    assert_enqueued_jobs 1, only: Evidence::SuggestPlacementsJob
  end

  should "skip a stranded item that already holds a suggestion" do
    ActsAsTenant.with_tenant(@tenant) do
      create(:evidence_placement_suggestion, tenant: @tenant, item: @stranded,
        capability_stable_id: @collaboration.stable_id, level_ordinal: 3, valence: "demonstrated", confidence: 0.7)
    end

    assert_includes run_task, "Dry run: 0 stranded feedback items"
  end
end
