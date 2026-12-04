# frozen_string_literal: true

require "test_helper"

# Who the decline dialog says will read the reason.
class EvidenceDeclineAudienceTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @peer_user = create(:user, password: "password123")
    @framework_id = SecureRandom.uuid_v7

    ActsAsTenant.with_tenant(@tenant) do
      @manager = create(:person, tenant: @tenant, name: "Morgan Manager")
      @report = create(:person, tenant: @tenant, name: "Alex Report", manager: @manager)
      @peer = create(:person, tenant: @tenant, email: @peer_user.email, name: "Jordan Peer")
      create(:tenant_user, tenant: @tenant, user: @peer_user, person: @peer, role: :member)
      [ @manager, @report, @peer ].each do |person|
        create(:person_framework_assignment, tenant: @tenant, person_id: person.id, framework_id: @framework_id)
      end
    end
    sign_in @peer_user
  end

  def ask(from:, about:)
    ActsAsTenant.with_tenant(@tenant) do
      create(:evidence_request, tenant: @tenant, requester: from, requestee: @peer, person_id: about.id,
                                framework_id: @framework_id)
    end
  end

  def audience_for(request)
    get evidence_conversation_path(request.requested_by_id)
    css_select("##{Views::Evidence::DeclineRequestModal.dom_id_for(request)} [data-testid='decline-audience']").first&.text
  end

  should "name the requester and their managers when someone asked about themselves" do
    assert_equal "Alex Report and their managers will see your reason.", audience_for(ask(from: @report, about: @report))
  end

  should "name only the requester when nobody manages them" do
    assert_equal "Morgan Manager will see your reason.", audience_for(ask(from: @manager, about: @manager))
  end

  should "name only the requester when they asked about someone else" do
    assert_equal "Morgan Manager will see your reason.", audience_for(ask(from: @manager, about: @report))
  end

  should "name only the requester when everyone above them has left or been forgotten" do
    ActsAsTenant.with_tenant(@tenant) { @manager.update!(status: "inactive") }
    assert_equal "Alex Report will see your reason.", audience_for(ask(from: @report, about: @report))
  end

  should "name the managers when someone active sits above a manager who has left" do
    ActsAsTenant.with_tenant(@tenant) do
      @manager.update!(manager: create(:person, tenant: @tenant, name: "Casey Skip"), status: "inactive")
    end
    assert_equal "Alex Report and their managers will see your reason.", audience_for(ask(from: @report, about: @report))
  end

  should "name the managers when someone active sits above a forgotten manager" do
    ActsAsTenant.with_tenant(@tenant) do
      skip_level = create(:person, tenant: @tenant, name: "Casey Skip")
      @manager.update!(manager: skip_level)
      @manager.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    end
    assert_equal "Alex Report and their managers will see your reason.", audience_for(ask(from: @report, about: @report))
  end

  should "name only the requester when the only manager who could read it is the one declining" do
    manager_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      @manager.update!(email: manager_user.email)
      create(:tenant_user, tenant: @tenant, user: manager_user, person: @manager, role: :member)
    end
    request = ActsAsTenant.with_tenant(@tenant) do
      create(:evidence_request, tenant: @tenant, requester: @report, requestee: @manager, person_id: @report.id,
                                framework_id: @framework_id)
    end
    sign_in manager_user

    assert_equal "Alex Report will see your reason.", audience_for(request)
  end

  should "refuse someone who wasn't asked, and show them no decline dialog" do
    request = ask(from: @report, about: @report)
    outsider_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      outsider = create(:person, tenant: @tenant, email: outsider_user.email, name: "Sam Outsider")
      create(:tenant_user, tenant: @tenant, user: outsider_user, person: outsider, role: :member)
    end
    sign_in outsider_user

    post decline_evidence_request_path(request), params: { evidence_request: { reason: "Not me." } }
    assert_response :redirect
    assert_equal "pending", ActsAsTenant.with_tenant(@tenant) { request.reload.status }

    get evidence_conversation_path(request.requested_by_id)
    follow_redirect! while response.redirect?
    assert_response :success
    assert_equal evidence_conversation_path(@report.id), path
    assert_select "##{Views::Evidence::DeclineRequestModal.dom_id_for(request)}", count: 0
  end
end
