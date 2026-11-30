# frozen_string_literal: true

require "test_helper"

class OrganisationLinkTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @admin_user = create(:user, password: "password123")
    @owner_user = create(:user, password: "password123")
    @member_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      owner = create(:person, tenant: @tenant, name: "Gale Orrin")
      @owner_membership = create(:tenant_user, tenant: @tenant, user: @owner_user, person: owner, role: :member)
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .add_unit_owner(@org[:payments], owner.id, effective_on: "2026-01-01")
      @member_membership = create(:tenant_user, tenant: @tenant, user: @member_user, person: create(:person, tenant: @tenant), role: :member)
    end
  end

  def organisation_links = Nokogiri::HTML5(response.body).css("a[href='#{tenant_org_graph_path}']").select { it.text.strip == "Organisation" }

  def owner_lookups
    count = 0
    counter = ->(*, payload) { count += 1 if payload[:sql].include?("org_unit_owners") }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { yield }
    count
  end

  should "show the link to an owner on every page, and not to an admin or a member with no right" do
    [ [ @owner_user, true ], [ @admin_user, false ], [ @member_user, false ] ].each do |user, shown|
      sign_in user
      [ root_path, tenant_org_graph_path(unit: @org[:payments]) ].each do |path|
        get path
        next assert_redirected_to(root_path) if path != root_path && user == @member_user

        assert_response :success
        assert_equal shown, organisation_links.any?, "#{user == @owner_user ? 'owner' : user == @admin_user ? 'admin' : 'member'} on #{path}"
      end
      sign_out user
    end
  end

  should "show the link for the person an admin views as, not for the admin" do
    sign_in @admin_user
    [ [ @owner_membership, true ], [ @member_membership, false ] ].each do |membership, shown|
      post impersonation_path, params: { tenant_user_id: membership.id }
      get root_path

      assert_response :success
      assert_equal shown, organisation_links.any?, membership == @owner_membership ? "as the owner" : "as the member"
      delete impersonation_path
    end
  end

  should "look up an owner's units once a request, for the Units view and its link alike" do
    sign_in @owner_user

    assert_equal 1, owner_lookups { get root_path }
    assert_equal 1, owner_lookups { get tenant_org_graph_path(unit: @org[:payments]) }
  end
end
