# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# A unit owner's right to change a structure reads the owners a structure
# rebuild replays, so mid-rebuild a taxonomy write says so, not that they
# can't see units.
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

  def call(operation, **params)
    context = AuthorizationContext.new(user: @owner.user, tenant_user: @owner, person: @owner.person)
    ActsAsTenant.with_tenant(@tenant) { operation.call(context:, params:) }
  end

  should "tell a unit owner who manages someone that unit and taxonomy writes wait for the rebuild" do
    ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, manager_id: @owner.person.id) }
    rebuild = rebuild_connection
    rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.lock_key(OrgGraph::Projections::Structure::PROJECTION_NAME)})")
    ActsAsTenant.with_tenant(@tenant) { OrgUnitOwner.where(unit_id: [ @org[:payments], @ledger ]).delete_all }

    writes = {
      "add a level" => -> { call(Operations::OrgGraph::AddLevel, name: "Pod", structure_unit_id: @org[:payments]) },
      "retire" => -> { call(Operations::OrgGraph::RetireUnit, unit_id: @ledger) },
      "create a unit" => -> { call(Operations::OrgGraph::CreateUnit, name: "Pod", level_id: @org[:squad], parent_id: @org[:payments]) },
      "rename" => -> { call(Operations::OrgGraph::RenameUnit, unit_id: @ledger, name: "Books") }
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
