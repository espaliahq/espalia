# frozen_string_literal: true

require "application_system_test_case"

# A manager reads a report's requests about themselves in the report's
# thread, with nothing to act on, at both viewports.
class EvidenceHubLineRequestsSystemTest < ApplicationSystemTestCase
  DESKTOP_SIZE = [ 1400, 1000 ].freeze
  MOBILE_SIZE = [ 375, 812 ].freeze

  setup do
    @tenant = create(:tenant)
    @manager_user = create(:user, password: "password123")

    ActsAsTenant.with_tenant(@tenant) do
      @manager = create(:person, tenant: @tenant, email: @manager_user.email, name: "Morgan Manager")
      @report = create(:person, tenant: @tenant, name: "Rep", manager: @manager)
      @peer = create(:person, tenant: @tenant, name: "Peer")
      @other = create(:person, tenant: @tenant, name: "Other")
      create(:tenant_user, tenant: @tenant, user: @manager_user, person: @manager, role: :member)

      @framework_id = SecureRandom.uuid_v7
      create(:framework_state, framework_id: @framework_id, name: "Eng")
      rf = create(:framework_role_family, framework_id: @framework_id, name: "Eng")
      role = create(:framework_role, role_family_id: rf.role_family_id, name: "SWE", code: "E", track: "ic")
      level = create(:framework_level, role_id: role.role_id, ordinal: 2, title: "Mid", code: "E2")
      cat = create(:framework_capability_category, framework_id: @framework_id, name: "Thinking", ordinal: 1)
      cap = create(:framework_capability, category_id: cat.category_id, name: "Critical Thinking")
      create(:framework_capability_role_binding, capability_id: cap.capability_id, role_id: role.role_id, weight: 1.0)
      cell = { capability_stable_id: cap.stable_id, level_ordinal: 2 }
      handler = PersonDevelopment::CommandHandler.new
      handler.assign_to_framework(@report.id, @framework_id, role.role_id, level.level_id)

      @open_id = SecureRandom.uuid_v7
      handler.request_evidence(@report.id, @framework_id, @open_id,
        requested_by_id: @report.id, requestee_person_id: @peer.id, **cell,
        message: "How did the launch review go?")
      @declined_id = SecureRandom.uuid_v7
      handler.request_evidence(@report.id, @framework_id, @declined_id,
        requested_by_id: @report.id, requestee_person_id: @other.id, **cell,
        message: "Any notes on the migration?")
      handler.decline_evidence_request(@report.id, @framework_id, @declined_id,
        declined_by_id: @other.id, reason: "I wasn't on the migration.")
    end
  end

  def request_dom_id(id) = ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(id).dom_id }

  def assert_read_only_requests
    assert_selector "##{request_dom_id(@open_id)}", text: "How did the launch review go?"
    assert_selector "##{request_dom_id(@declined_id)}-declined", text: "I wasn't on the migration."
    within("[data-testid='conversation-thread']") do
      assert_no_button "Respond"
      assert_no_button "Decline"
      assert_no_button "Send a nudge"
      assert_no_link "Cancel request"
    end
  end

  should "show the report's requests and a decline reason, with nothing to act on, on desktop" do
    page.driver.browser.manage.window.resize_to(*DESKTOP_SIZE)
    sign_in_as(@manager_user)
    visit evidence_report_conversation_path(@report.id)

    assert_read_only_requests
  end

  should "show the same on its own screen, on mobile" do
    page.driver.browser.manage.window.resize_to(*MOBILE_SIZE)
    sign_in_as(@manager_user)
    visit evidence_report_conversation_path(@report.id)

    assert_selector "[data-testid='conversation-thread']", visible: true
    assert_read_only_requests
    assert_no_sideways_overflow
  end
end
