# frozen_string_literal: true

require "test_helper"

# A manager reads the requests a report made about themselves in that
# report's thread, and can do nothing with them.
class EvidenceHubLineRequestsTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @manager_user = create(:user, password: "password123")
    @report_user = create(:user, password: "password123")
    @framework_id = SecureRandom.uuid_v7

    ActsAsTenant.with_tenant(@tenant) do
      @manager = create(:person, tenant: @tenant, email: @manager_user.email, name: "Morgan Manager")
      @report = create(:person, tenant: @tenant, email: @report_user.email, name: "Alex Report", manager: @manager)
      @peer = create(:person, tenant: @tenant, name: "Jordan Peer")
      @other = create(:person, tenant: @tenant, name: "Priya Other")
      create(:tenant_user, tenant: @tenant, user: @manager_user, person: @manager, role: :member)
      create(:tenant_user, tenant: @tenant, user: @report_user, person: @report, role: :member)
      [ @manager, @report, @peer, @other ].each do |person|
        create(:person_framework_assignment, tenant: @tenant, person_id: person.id, framework_id: @framework_id)
      end

      @pending = create(:evidence_request, tenant: @tenant, requester: @report, requestee: @peer, person_id: @report.id,
                                           framework_id: @framework_id, requested_at: 3.days.ago)
      @declined = create(:evidence_request, tenant: @tenant, requester: @report, requestee: @other, person_id: @report.id,
                                            framework_id: @framework_id, requested_at: 2.days.ago, status: "declined",
                                            decline_reason: "I haven't worked with Alex this quarter.", declined_at: 1.day.ago)
    end
    sign_in @manager_user
  end

  should "show the report's requests and the reason one was declined" do
    get evidence_report_conversation_path(@report.id)

    assert_response :success
    assert_select "##{@pending.dom_id}"
    assert_select "##{@declined.dom_id}"
    assert_select "##{@declined.dom_id}-declined", text: /I haven't worked with Alex this quarter\./
  end

  should "say who was asked in the report's row, never that the manager was" do
    ActsAsTenant.with_tenant(@tenant) { @pending.update_columns(requested_at: 1.minute.ago) }
    get evidence_report_conversation_path(@report.id)

    assert_select "[data-testid='conversation-row'][data-person-id='#{@report.id}']", text: /Alex asked Jordan for feedback/
    assert_select "[data-testid='conversation-row']", text: /asked you/, count: 0
  end

  should "offer the manager nothing to do with them" do
    get evidence_report_conversation_path(@report.id)

    [ @pending, @declined ].each do |request|
      assert_select "##{request.dom_id} button", count: 0
      assert_select "##{request.dom_id} form", count: 0
      assert_select "##{request.dom_id} a[data-turbo-method]", count: 0
    end
    assert_select "##{Views::Evidence::DeclineRequestModal.dom_id_for(@pending)}", count: 0
  end

  should "write nothing and mark nothing read for the report" do
    event = Noticed::Event.create!(type: "EvidenceRequestDeclinedNotifier",
                                   params: { tenant_id: @tenant.id, request_id: @declined.id })
    reports_own = Noticed::Notification.create!(type: "EvidenceRequestDeclinedNotifier::Notification", event: event,
                                                recipient: @report_user)

    assert_no_difference [ "Noticed::Event.count", "Noticed::Notification.count" ] do
      get evidence_report_conversation_path(@report.id)
    end
    assert_nil reports_own.reload.read_at
  end

  should "show someone outside the line and the request neither the requests nor the reason" do
    outsider_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      outsider = create(:person, tenant: @tenant, email: outsider_user.email, name: "Sam Outsider")
      create(:tenant_user, tenant: @tenant, user: outsider_user, person: outsider, role: :member)
    end
    sign_in outsider_user

    get evidence_report_conversation_path(@report.id)
    follow_redirect! while response.redirect?

    assert_response :success
    assert_equal evidence_conversation_path(@report.id), path
    assert_select "##{@pending.dom_id}", count: 0
    assert_select "##{@declined.dom_id}", count: 0
    assert_no_match(/I haven't worked with Alex this quarter/, response.body)
  end
end
