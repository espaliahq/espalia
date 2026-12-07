# frozen_string_literal: true

require "test_helper"
require_relative "../support/slack_fixture"

# A Slack draft's token rides every step of the evidence modal
# ([#735](https://github.com/espaliahq/espalia/issues/735)). A
# nested or repeated one reads as no draft: each page still loads, and the
# save records the feedback without consuming any draft.
class EvidenceDraftTokenParamsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include SlackFixture

  POISONS = [ { x: "y" }, [ "zz9" ] ].freeze

  setup do
    build_slack_fixture
    @draft = ActsAsTenant.with_tenant(@tenant) do
      FeedbackDraft.create!(tenant: @tenant, author_email: @giver_user.email, recipient_person_id: @recipient.id,
                            assignment_id: @assignment.id, content: "Ran the incident call calmly.", evidence_type: "observation")
    end
    sign_in @giver_user
  end

  should "load each step of the modal as though no draft were named" do
    POISONS.each do |token|
      get evidence_modal_path(mode: "give", return_to: "hub", draft_token: token)
      assert_response :success, "give with draft_token=#{token.inspect}"
      assert_select "[data-draft-token], input[name='draft_token']", false

      get recipients_evidence_modal_path(q: "Alex", return_to: "hub", draft_token: token)
      assert_response :success, "recipients with draft_token=#{token.inspect}"
      assert_select "a[href*='draft_token']", false

      get evidence_modal_path(mode: "new", assignment_id: @assignment.id, return_to: "hub", draft_token: token)
      assert_response :success, "new with draft_token=#{token.inspect}"
      assert_select "input[name='draft_token']", false
      assert_select "textarea#evm-content", text: ""
    end
  end

  should "load each step as though a nested return path, query or cell were never sent" do
    POISONS.each do |value|
      get evidence_modal_path(mode: "give", return_to: value)
      assert_response :success, "give with return_to=#{value.inspect}"

      %i[q return_to].each do |key|
        get recipients_evidence_modal_path, params: { q: "Alex", return_to: "hub", key => value }
        assert_response :success, "recipients with #{key}=#{value.inspect}"
      end

      %i[return_to capability_stable_id level_ordinal].each do |key|
        get evidence_modal_path, params: { mode: "new", assignment_id: @assignment.id, return_to: "hub", key => value }
        assert_response :success, "new with #{key}=#{value.inspect}"
      end
    end
  end

  should "record the feedback and leave every draft open" do
    POISONS.each do |token|
      post evidence_items_path, params: { return_to: "hub", draft_token: token,
                                          evidence: { assignment_id: @assignment.id, evidence_type: "observation", content: "Kept the room calm." } }
      assert_redirected_to evidence_hub_path, "create with draft_token=#{token.inspect}"
    end

    assert_nil @draft.reload.consumed_at
    ActsAsTenant.with_tenant(@tenant) { assert_equal 2, EvidenceItem.unplaced.for_person(@recipient.id).count }
  end

  should "still carry and consume a plain token" do
    get evidence_modal_path(mode: "new", assignment_id: @assignment.id, return_to: "hub", draft_token: @draft.token)
    assert_select "input[name='draft_token'][value='#{@draft.token}']"

    post evidence_items_path, params: { return_to: "hub", draft_token: @draft.token,
                                        evidence: { assignment_id: @assignment.id, evidence_type: "observation", content: "Kept the room calm." } }
    assert_not_nil @draft.reload.consumed_at
  end
end
