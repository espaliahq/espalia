# frozen_string_literal: true

require "test_helper"
require_relative "../../support/placement_suggestion_fixture"

class Assessments::FeedbackToPlaceTest < ActiveSupport::TestCase
  include PlacementSuggestionFixture

  setup { build_placement_fixture }
  teardown { ActsAsTenant.current_tenant = nil }

  should "list a person's own self feedback a publish stranded" do
    mine = record_self_feedback(placed_on: @ownership)
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.migrate_framework_version(@alex.id, @framework_id, 1, 2,
        [ { from_stable_id: @ownership.stable_id, to_stable_id: nil, mapping_type: "archived", requires_reassessment: false } ])

      assert_equal [ mine.id ], Assessments::FeedbackToPlace.new(@alex).about_viewer.map(&:id)
    end
  end
end
