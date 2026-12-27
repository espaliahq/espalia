# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# Every Units-view drawer asks who may open it under the structure guard, so
# mid-rebuild it says the Org Graph is being rebuilt to everyone, admins and
# editors included, and never that an owner isn't allowed.
class Tenant::OrgUnitsGateRebuildControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture
  include RebuildLock

  REBUILDING = ProjectionVersion::Rebuilding.new.message

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @owner_user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      @owner = create(:tenant_user, tenant: @tenant, user: @owner_user, role: :member, person: create(:person, tenant: @tenant)).person
      @ledger = own_two_squads(@tenant, @org, @owner)
      @archive = SecureRandom.uuid_v7
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.create_unit(@archive, "Archive", level_id: @org[:squad], parent_id: @org[:platform], effective_on: Date.current)
      structure.retire_unit(@archive, effective_on: Date.current)
    end
  end

  # The rebuild's lock, held once it has reset the owners but not yet the units.
  def while_owners_unreplayed
    rebuild = rebuild_connection
    rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.lock_key(OrgGraph::Projections::Structure::PROJECTION_NAME)})")
    ActsAsTenant.with_tenant(@tenant) do
      OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all
      OrgUnit.where(id: @archive).delete_all
    end
    yield
  ensure
    finish_rebuild(rebuild, nil)
  end

  def drawers
    unit = @org[:payments]
    {
      "open the unit" => -> { get edit_tenant_org_unit_path(unit) },
      "move the unit" => -> { patch tenant_org_unit_path(unit), params: { org_unit: { parent_id: @org[:platform] } } },
      "pick an owner" => -> { get candidates_tenant_org_unit_path(unit, frame: "owner-candidates") },
      "add an owner" => -> { post tenant_org_unit_owners_path(unit), params: { person_ids: [ @org[:ezra].id ] } },
      "remove an owner" => -> { delete tenant_org_unit_owner_path(unit, @owner.id) },
      "retire" => -> { get new_tenant_org_unit_retirement_path(unit) },
      "merge" => -> { get new_tenant_org_unit_merge_path(unit) },
      "split" => -> { get new_tenant_org_unit_split_path(unit) },
      "declare a structure" => -> { get new_tenant_org_unit_structure_declaration_path(unit) },
      "withdraw a structure" => -> { get new_tenant_org_unit_structure_withdrawal_path(unit) },
      "move a structure" => -> { get new_tenant_org_unit_structure_move_path(unit) },
      "create a unit" => -> { get new_tenant_org_unit_creation_path(parent_id: unit) },
      "edit a structure" => -> { get edit_tenant_org_structure_path(unit) },
      "a retired unit" => -> { get tenant_org_retired_unit_path(@archive) },
      "save a retirement" => -> { post tenant_org_unit_retirement_path(unit) },
      "save a merge" => -> { post tenant_org_unit_merge_path(unit), params: { into_unit_id: @ledger } },
      "save a new unit" => -> { post tenant_org_unit_creation_path, params: { parent_id: unit, name: "Pod", level_id: @org[:squad] } }
    }
  end

  should "tell a unit owner each Units-view drawer is being rebuilt while their owners are not replayed" do
    sign_in @owner_user
    assert_drawers_say_rebuilding
  end

  should "tell a unit owner who manages someone each Units-view drawer is being rebuilt, though the Units view opens" do
    ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, manager_id: @owner.id) }
    sign_in @owner_user
    assert_drawers_say_rebuilding
  end

  should "tell an admin each Units-view drawer is being rebuilt" do
    admin = create(:user)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: admin, role: :admin) }
    sign_in admin
    assert_drawers_say_rebuilding
  end

  should "tell an Org Graph editor each Units-view drawer is being rebuilt" do
    editor = create(:user)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: editor, role: :member, org_graph_editor: true) }
    sign_in editor
    assert_drawers_say_rebuilding
  end

  # Read from the session, which holds only what this request set: the flash
  # also holds the last request's alert, unread since no redirect was followed.
  def answered_rebuilding?
    response.redirect? && session.dig("flash", "flashes").to_h.values_at("alert", "drawer_alert").include?(REBUILDING)
  end

  def assert_drawers_say_rebuilding
    refused = while_owners_unreplayed do
      drawers.filter_map do |name, request|
        request.call
        name unless answered_rebuilding?
      end
    end
    assert_empty refused

    replay(@tenant, OrgGraph::Projections::Structure)
    get new_tenant_org_unit_retirement_path(@org[:payments])
    assert_response :success
  end
end
