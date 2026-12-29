# frozen_string_literal: true

require "application_system_test_case"
require_relative "../support/placement_suggestion_fixture"

# Feedback a publish stranded by retiring the capability it was on, at both
# viewports: the hub's Feedback to place row says where it was, and the
# assessee places it again by accepting a suggestion.
class EvidenceStrandedSystemTest < ApplicationSystemTestCase
  include PlacementSuggestionFixture

  DESKTOP_SIZE = [ 1400, 1400 ].freeze
  MOBILE_SIZE = [ 375, 812 ].freeze

  setup do
    resize_page_to(*DESKTOP_SIZE)
    build_placement_fixture
    @item = record_peer_feedback(placed_on: @ownership)
    ActsAsTenant.with_tenant(@tenant) do
      PersonDevelopment::CommandHandler.new.migrate_framework_version(@alex.id, @framework_id, 1, 2,
        [ { from_stable_id: @ownership.stable_id, to_stable_id: nil, mapping_type: "archived", requires_reassessment: false } ])
      @ownership.update!(status: "archived")
    end
    with_fake_suggestion_model(proposals: [ proposal(@collaboration) ]) { Evidence::SuggestPlacementsJob.perform_now(@item.id) }
    @suggestion = ActsAsTenant.with_tenant(@tenant) { EvidencePlacementSuggestion.find_by!(evidence_id: @item.id) }
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |name, size|
    should "say where stranded feedback was and place it again from a suggestion, on #{name}" do
      resize_page_to(*size)
      sign_in_as(@alex_user)
      visit evidence_hub_path

      within("[data-testid='needs-you-place']") { assert_text "was on Ownership, now retired" }
      assert page.evaluate_script("document.documentElement.scrollWidth <= window.innerWidth"),
        "the row must fit the viewport"

      visit evidence_hub_item_path(@item.id)
      click_selector_with_js_fallback("li[data-suggestion-id='#{@suggestion.id}'] form[action$='/accept'] button",
                                      expect_text: "Placed on Collaboration · E3 as Demonstrates.")
      ActsAsTenant.with_tenant(@tenant) do
        assert_equal [ [ @collaboration.stable_id, "active" ] ],
          EvidenceLink.active.where(evidence_id: @item.id).pluck(:capability_stable_id, :link_status)
      end

      visit evidence_hub_path
      assert_no_selector "[data-testid='needs-you-place']"
    end
  end

  { "desktop" => DESKTOP_SIZE, "mobile" => MOBILE_SIZE }.each do |name, size|
    should "list stranded feedback in the assessment's activity as waiting to be placed, on no cell, on #{name}" do
      resize_page_to(*size)
      sign_in_as(@alex_user)
      visit assessment_path(@assignment)
      wait_for_stimulus "activity-pane"
      toggle_activity_pane
      assert_selector "turbo-frame#assessment-matrix[complete]", visible: :all
      wait_for_stimulus "activity-feed"
      page.execute_script(<<~JS)
        const wrapper = document.querySelector("[data-controller~='activity-feed']");
        window.Stimulus.getControllerForElementAndIdentifier(wrapper, "activity-feed").clearFocus();
      JS

      entry = find("#activity-entry-evidence_recorded-#{@item.id}", text: "not yet placed on a capability")
      assert_not_includes entry[:"data-action"].to_s, "focusEntry"
    end
  end

  should "show the manager the same row about their report, and the retired capability in recent activity" do
    sign_in_as(@morgan_user)
    visit evidence_hub_path
    within("[data-testid='needs-you-place']") do
      assert_text "about Alex"
      assert_text "was on Ownership, now retired"
    end

    visit root_path
    assert_text "Ownership L3 (retired capability)"
  end
end
