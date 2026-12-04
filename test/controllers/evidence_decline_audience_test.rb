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
    assert_equal "Alex Report and Alex Report's managers will see your reason.", audience_for(ask(from: @report, about: @report))
  end

  should "name only the requester when nobody manages them" do
    assert_equal "Morgan Manager will see your reason.", audience_for(ask(from: @manager, about: @manager))
  end

  should "name only the requester when they asked about someone else" do
    assert_equal "Morgan Manager will see your reason.", audience_for(ask(from: @manager, about: @report))
  end
end
