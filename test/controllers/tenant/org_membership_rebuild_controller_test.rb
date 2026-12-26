# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"
require "minitest/mock"

# The unit drawer reads its unit, and an owner's right to open it, from the
# tables a structure rebuild replays, so a membership write there says the
# Org Graph is being rebuilt, never that the unit is missing or not allowed.
class Tenant::OrgMembershipRebuildControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture
  include RebuildLock

  REBUILDING = ProjectionVersion::Rebuilding.new.message

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @admin_user = create(:user)
    @owner_user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      owner = create(:tenant_user, tenant: @tenant, user: @owner_user, role: :member, person: create(:person, tenant: @tenant))
      @ledger = own_two_squads(@tenant, @org, owner.person)
    end
  end

  def membership(person, key)
    ActsAsTenant.with_tenant(@tenant) { OrgMembership.find_by(person_id: @org[person].id, unit_id: key) }
  end

  # The rebuild's lock, held before it has reset anything, so every unit still reads as before.
  def holding_structure_lock
    rebuild = rebuild_connection
    rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.lock_key(OrgGraph::Projections::Structure::PROJECTION_NAME)})")
    yield
  ensure
    finish_rebuild(rebuild, nil)
  end

  def unit_drawer_writes
    [
      -> { post tenant_org_unit_members_path(@org[:payments]), params: { person_ids: [ @org[:ezra].id ] } },
      -> { patch tenant_org_unit_member_path(@org[:payments], @org[:dot]), params: { unit_id: @ledger } },
      -> { delete tenant_org_unit_member_path(@org[:payments], @org[:dot]) }
    ]
  end

  should "tell an admin the Org Graph is being rebuilt, not that the unit is missing" do
    sign_in @admin_user

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      unit_drawer_writes.each do |write|
        write.call
        assert_equal REBUILDING, flash[:alert]
      end
    end
    assert membership(:dot, @org[:payments])
  end

  should "tell a unit owner the Org Graph is being rebuilt while their units are not replayed" do
    sign_in @owner_user

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      unit_drawer_writes.each do |write|
        write.call
        assert_equal REBUILDING, flash[:alert]
      end
    end
  end

  should "tell a unit owner the Org Graph is being rebuilt while their unit is back but its owners are not" do
    sign_in @owner_user

    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }
      unit_drawer_writes.each do |write|
        write.call
        assert_equal REBUILDING, flash[:alert]
      end
    end
    assert_nil membership(:ezra, @org[:payments])
  end

  should "tell a unit owner adding a team from the person drawer that the Org Graph is being rebuilt" do
    sign_in @owner_user

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      post tenant_org_person_memberships_path(@org[:ezra]), params: { unit_id: @org[:payments] }
      assert_equal REBUILDING, flash[:alert] || flash[:drawer_alert]
    end
    assert_nil membership(:ezra, @org[:payments])
  end

  should "send a page that refers to itself home, though a proxy changed its scheme" do
    sign_in @owner_user
    units_view = tenant_org_graph_path(unit: @org[:payments])

    while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
      get units_view, headers: { "Referer" => "https://www.example.com#{units_view}" }
    end
    assert_redirected_to root_path
    assert_equal REBUILDING, flash[:alert]
  end

  should "keep how many of a batch were saved when the drawer can't open mid-rebuild" do
    sign_in @admin_user
    add = Operations::OrgGraph::AddMember.method(:call)
    calls = 0
    once = lambda do |**args|
      calls += 1
      raise Operations::Base::RebuildingError, REBUILDING if calls > 1

      add.call(**args)
    end

    Operations::OrgGraph::AddMember.stub(:call, once) do
      post tenant_org_unit_members_path(@org[:payments]), params: { person_ids: [ @org[:ezra].id, @org[:cyril].id ] }
    end
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) { follow_redirect! }

    assert_response :see_other
    assert_equal "Saved 1 of 2. #{REBUILDING}", flash[:alert]
    assert membership(:ezra, @org[:payments])
  end

  should "keep how many of a batch were saved when the refusal sends a unit owner back twice" do
    sign_in @owner_user
    units_view = tenant_org_graph_url(unit: @org[:payments])
    add = Operations::OrgGraph::AddMember.method(:call)
    calls = 0
    once = lambda do |**args|
      calls += 1
      raise Operations::Base::RebuildingError, REBUILDING if calls > 1

      add.call(**args)
    end

    Operations::OrgGraph::AddMember.stub(:call, once) do
      post tenant_org_unit_members_path(@org[:payments]), params: { person_ids: [ @org[:ezra].id, @org[:cyril].id ] }
    end
    drawer = response.location

    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }
      get drawer, headers: { "Referer" => units_view }
      assert_redirected_to units_view

      get units_view, headers: { "Referer" => units_view }
      assert_redirected_to root_path
      assert_equal "Saved 1 of 2. #{REBUILDING}", flash[:alert]
    end
  end

  should "still say a removal went through when the drawer after it can't open mid-rebuild" do
    sign_in @owner_user
    units_view = tenant_org_graph_url(unit: @org[:payments])
    delete tenant_org_unit_member_path(@org[:payments], @org[:dot].id)
    drawer = response.location
    notice = flash[:notice]

    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }
      get drawer, headers: { "Referer" => units_view }
      assert_redirected_to units_view

      get units_view, headers: { "Referer" => units_view }
      assert_redirected_to root_path
      assert_equal notice, flash[:notice]
      assert_equal REBUILDING, flash[:alert]
    end
    assert_match "Removed from", notice
  end

  should "land a refused unit owner on the rebuild's message, not a refusal or a loop back to the drawer" do
    sign_in @owner_user
    drawer = edit_tenant_org_unit_url(@org[:payments])

    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }
      post tenant_org_unit_members_path(@org[:payments]), params: { person_ids: [ @org[:ezra].id ] }, headers: { "Referer" => drawer }
      assert_redirected_to drawer

      get drawer, headers: { "Referer" => drawer }
      assert_redirected_to root_path
      assert_equal REBUILDING, flash[:alert]
    end
  end

  should "send a unit owner refused by the Units view mid-rebuild home with the rebuild's message, not round in a loop" do
    sign_in @owner_user
    units_view = tenant_org_graph_url(unit: @org[:payments])

    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }
      get edit_tenant_org_unit_path(@org[:payments]), headers: { "Referer" => units_view }
      assert_redirected_to units_view

      get units_view, headers: { "Referer" => units_view }
      assert_redirected_to root_path
      assert_equal REBUILDING, flash[:alert]
    end
  end

  should "give a unit owner the drawer's controls once a rebuild has ended" do
    sign_in @owner_user
    holding_structure_lock do
      ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }
      get edit_tenant_org_unit_path(@org[:payments])
      assert_equal REBUILDING, flash[:alert]
    end
    replay(@tenant, OrgGraph::Projections::Structure)

    get edit_tenant_org_unit_path(@org[:payments])
    assert_response :success
    assert_includes response.body, "Add people"
  end

  should "let a unit owner add a member once a rebuild has ended" do
    sign_in @owner_user
    while_rebuilding(@tenant, OrgGraph::Projections::Structure) { nil }
    replay(@tenant, OrgGraph::Projections::Structure)

    post tenant_org_unit_members_path(@org[:payments]), params: { person_ids: [ @org[:ezra].id ] }

    assert membership(:ezra, @org[:payments])
  end
end
