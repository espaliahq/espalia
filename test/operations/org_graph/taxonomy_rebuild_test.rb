# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# The unit and taxonomy writes ask who may make them under the structure
# guard, so mid-rebuild they say so to everyone, and a unit owner never hears
# that they can't see units.
class Operations::OrgGraph::TaxonomyRebuildTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include RebuildLock

  REBUILDING = ProjectionVersion::Rebuilding.new.message

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @owner = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
      @ledger = own_two_squads(@tenant, @org, @owner.person)
    end
  end

  def call(operation, as: @owner, **params)
    context = AuthorizationContext.new(user: as.user, tenant_user: as, person: as.person)
    ActsAsTenant.with_tenant(@tenant) { operation.call(context:, params:) }
  end

  def assert_writes_wait_for_rebuild(as)
    rebuild = rebuild_connection
    rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.lock_key(OrgGraph::Projections::Structure::PROJECTION_NAME)})")
    ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }

    writes = {
      "add a level" => -> { call(Operations::OrgGraph::AddLevel, as:, name: "Pod", structure_unit_id: @org[:payments]) },
      "retire" => -> { call(Operations::OrgGraph::RetireUnit, as:, unit_id: @ledger) },
      "create a unit" => -> { call(Operations::OrgGraph::CreateUnit, as:, name: "Pod", level_id: @org[:squad], parent_id: @org[:payments]) },
      "rename" => -> { call(Operations::OrgGraph::RenameUnit, as:, unit_id: @ledger, name: "Books") }
    }
    refused = writes.filter_map do |name, write|
      write.call
      name
    rescue StandardError => e
      "#{name}: #{e.message}" unless e.message == REBUILDING
    end
    assert_empty refused
  ensure
    finish_rebuild(rebuild, nil)
  end

  should "tell a unit owner who manages someone that unit and taxonomy writes wait for the rebuild" do
    ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, manager_id: @owner.person.id) }
    assert_writes_wait_for_rebuild(@owner)
  end

  should "tell an admin that unit and taxonomy writes wait for the rebuild" do
    admin = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    assert_writes_wait_for_rebuild(admin)
  end

  should "tell an Org Graph editor that unit and taxonomy writes wait for the rebuild" do
    editor = ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant))
    end
    assert_writes_wait_for_rebuild(editor)
  end

  should "let an admin rename a unit outside a rebuild" do
    admin = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    call(Operations::OrgGraph::RenameUnit, as: admin, unit_id: @ledger, name: "Books")
    assert_equal "Books", ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@ledger).name }
  end

  should "tell a unit owner a taxonomy write waits for the rebuild while their owners are not replayed" do
    rebuild = rebuild_connection
    rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.lock_key(OrgGraph::Projections::Structure::PROJECTION_NAME)})")
    ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }

    error = assert_raises(Operations::Base::ParameterError) do
      call(Operations::OrgGraph::AddLevel, name: "Pod", structure_unit_id: @org[:payments])
    end
    assert_equal REBUILDING, error.message
  ensure
    finish_rebuild(rebuild, nil)
  end
end
