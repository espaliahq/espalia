# frozen_string_literal: true

require "test_helper"
require "rake"
require_relative "../support/placement_suggestion_fixture"

# evidence:suggestions:backfill_self — a dry run unless CONFIRM=1.
class EvidenceSuggestionsBackfillTaskTest < ActiveJob::TestCase
  include PlacementSuggestionFixture
  include LogErrorMessages

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task["evidence:suggestions:backfill_self"].reenable
    build_placement_fixture
    @item = record_self_feedback
    clear_enqueued_jobs
  end

  teardown do
    ActsAsTenant.current_tenant = nil
    ENV.delete("CONFIRM")
    ENV.delete("TENANT")
  end

  def run_task
    Evidence::SuggestionModel.stub(:configured?, true) do
      capture_io { Rake::Task["evidence:suggestions:backfill_self"].invoke }.first
    end
  end

  should "count what it would ask for and enqueue nothing by default" do
    output = run_task

    assert_includes output, "#{@tenant.slug}: 1"
    assert_includes output, "Dry run: 1 self feedback items would get suggestions"
    assert_includes output, "CONFIRM=1"
    assert_no_enqueued_jobs(only: Evidence::SuggestPlacementsJob)
  end

  should "enqueue one run per item with CONFIRM=1" do
    ENV["CONFIRM"] = "1"
    output = run_task

    assert_includes output, "Enqueued 1 suggestion runs"
    assert_enqueued_with(job: Evidence::SuggestPlacementsJob, args: [ @item.id ])
  end

  should "name a refused option by its class, with its message only while error messages are logged" do
    ENV["TENANT"] = "no-such-workspace"

    quiet = with_log_error_messages(false) { assert_raises(SystemExit) { run_task } }
    Rake::Task["evidence:suggestions:backfill_self"].reenable
    told = with_log_error_messages(true) { assert_raises(SystemExit) { run_task } }

    assert_equal "ArgumentError", quiet.message
    assert_equal 'ArgumentError: No workspace has the slug "no-such-workspace"', told.message
  end
end
