# frozen_string_literal: true

require "test_helper"

class Tenant::OrgRetiredUnitsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .retire_unit(@org[:payments], effective_on: "2026-02-01")
    end
  end

  context "as a tenant admin" do
    setup do
      @admin = user_for(role: :admin)
      sign_in @admin
    end

    should "show a retired unit's activity" do
      get tenant_org_retired_unit_path(@org[:payments])

      assert_response :success
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Payments/
    end

    should "answer a live unit, an unknown id and a malformed one as not found" do
      [ @org[:checkout], SecureRandom.uuid_v7, "not-a-unit" ].each do |id|
        sign_in @admin # a refused request saves no session
        get tenant_org_retired_unit_path(id)

        assert_response :not_found
      end
    end

    should "show a forgotten person as a former member" do
      get tenant_org_retired_unit_path(@org[:payments])
      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /Dot Fennick/

      ActsAsTenant.with_tenant(@tenant) do
        @org[:dot].update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
      end

      get tenant_org_retired_unit_path(@org[:payments])

      assert_select "##{Views::Tenant::OrgGraph::ActivitySidebar::ID}", text: /#{Person::FORMER_MEMBER}/
      assert_not_includes response.body, "Dot Fennick"
    end
  end

  context "as the manager of an Org Graph editor" do
    should "show it, as the editor sees it" do
      lead = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
      ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, manager: lead) }
      user_for(person: ActsAsTenant.with_tenant(@tenant) { lead.reload.line_below.first }, org_graph_editor: true)
      sign_in user_for(person: lead)

      get tenant_org_retired_unit_path(@org[:payments])

      assert_response :success
    end
  end

  context "as a member with no right" do
    should "refuse a retired unit and an unknown id alike" do
      member = user_for

      responses = [ @org[:payments], SecureRandom.uuid_v7 ].map do |id|
        sign_in member
        get tenant_org_retired_unit_path(id)
        [ response.status, response.location, flash[:alert] ]
      end

      assert_equal 302, responses.first.first
      assert_equal responses.first, responses.last
    end
  end

  private

  def user_for(role: :member, person: nil, org_graph_editor: false)
    create(:user).tap do |user|
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user:, role:, person:, org_graph_editor:) }
    end
  end
end
