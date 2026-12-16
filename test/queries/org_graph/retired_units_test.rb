# frozen_string_literal: true

require "test_helper"

class OrgGraph::RetiredUnitsTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.retire_unit(@org[:payments], effective_on: "2026-02-01")
      structure.retire_unit(@org[:platform], effective_on: "2026-03-01")
    end
  end

  should "list a unit's retired sub-units, the latest retired first, for a viewer who may open them" do
    assert_equal [ @org[:platform] ], as_tenant { retired_units(:admin).beneath(unit(@org[:engineering])).map(&:id) }
    assert_equal [ @org[:payments] ], as_tenant { retired_units(:admin).beneath(unit(@org[:checkout])).map(&:id) }
  end

  should "list none for a viewer who may open none" do
    assert_empty as_tenant { retired_units(:member).beneath(unit(@org[:engineering])) }
    assert_empty as_tenant { retired_units(:member).openable([ unit(@org[:payments]) ]) }
  end

  should "find a retired unit, and answer a live, unknown or unopenable one as not found" do
    assert_equal @org[:payments], as_tenant { retired_units(:admin).find(@org[:payments]).id }

    [ [ :admin, @org[:checkout] ], [ :admin, SecureRandom.uuid_v7 ], [ :admin, nil ], [ :member, @org[:payments] ] ].each do |role, id|
      assert_raises(ActiveRecord::RecordNotFound) { as_tenant { retired_units(role).find(id) } }
    end
  end

  private

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def unit(id) = OrgUnit.find(id)

  def retired_units(role)
    user = create(:user)
    tenant_user = as_tenant { create(:tenant_user, tenant: @tenant, user:, role:) }
    OrgGraph::RetiredUnits.new(OrgGraphPolicy.new(AuthorizationContext.new(user:, tenant_user:, person: nil), :org_graph))
  end
end
