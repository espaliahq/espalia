# frozen_string_literal: true

require "test_helper"
require_relative "../../support/org_graph_fixture"
require_relative "../../support/rebuild_lock"

class OrgGraph::PersonUnitsTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include RebuildLock

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    as_tenant { @org[:ezra].update!(department: "Analytics") }
  end

  should "show the department the HRIS sent for a tenant the feed doesn't place people for" do
    units = units_of(:brook, :ezra)

    assert_equal [ [], [ "Analytics" ] ], [ units[@org[:brook].id], units[@org[:ezra].id] ]
    assert_not units.from_org_graph?
  end

  context "for a fed tenant" do
    setup { @tenant.update!(person_development_fed_at: Time.current) }

    should "name each person's live units, and none for someone in none" do
      units = units_of(:brook, :dot, :ezra)

      assert_equal [ "Checkout", "Platform" ], units[@org[:brook].id]
      assert_equal [ "Payments" ], units[@org[:dot].id]
      assert_empty units[@org[:ezra].id]
      assert units.from_org_graph?
    end

    should "name each unit someone is in, even when two units share a name" do
      as_tenant do
        second = SecureRandom.uuid_v7
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .create_unit(second, "Payments", level_id: @org[:team], parent_id: @org[:engineering], effective_on: "2026-01-01")
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .set_membership(@org[:dot].id, second, allocation: 0.5, **PROVENANCE)
      end

      assert_equal [ "Payments", "Payments" ], units_of(:dot)[@org[:dot].id]
    end

    should "read every person's units in one query" do
      units = OrgGraph::PersonUnits.new(%i[ada brook dot].map { @org[it] }, tenant: @tenant)

      assert_queries_match(/FROM "org_memberships"/, count: 1) { as_tenant { %i[ada brook dot].map { units[@org[it].id] } } }
    end

    should "show the department the HRIS sent while the members projection is being rebuilt" do
      while_rebuilding(@tenant, OrgGraph::Projections::Members) do
        units = units_of(:ezra)

        assert_equal [ "Analytics" ], units[@org[:ezra].id]
        assert_not units.from_org_graph?
      end
    end

    should "show the department while the structure projection is being rebuilt" do
      while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
        units = units_of(:brook, :ezra)

        assert_equal [ [], [ "Analytics" ] ], [ units[@org[:brook].id], units[@org[:ezra].id] ]
        assert_not units.from_org_graph?
      end
    end
  end

  private

  def units_of(*names) = as_tenant { OrgGraph::PersonUnits.new(names.map { @org[it] }, tenant: @tenant).tap(&:from_org_graph?) }

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
