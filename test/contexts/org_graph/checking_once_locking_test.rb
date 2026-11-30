# frozen_string_literal: true

require "test_helper"

# checking_once holds one check of its caller for the whole block. That is
# safe only because removing an owner needs the structure's lock, which the
# block's transaction holds.
class OrgGraph::CheckingOnceLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  SYSTEM = OrgGraph::Authorization::SYSTEM
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @admin = create(:tenant_user, tenant: @tenant, role: :admin)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM).add_unit_owner(@org[:platform], @org[:ada].id, effective_on: "2026-02-01")
    end
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make an owner's removal wait for a block run under the structure's lock held shared" do
    placed, removed = race(first: -> { place_ezra_checking_once }, second: -> { remove_ada_as_owner })

    assert_equal [ :committed, :committed ], [ placed, removed ]
    ActsAsTenant.with_tenant(@tenant) do
      assert OrgGraph::Repository.new.load_person(@org[:ezra].id).membership_provider(@org[:platform]).present?
      assert_not OrgUnitOwner.exists?(unit_id: @org[:platform], person_id: @org[:ada].id)
    end
  end

  private

  def place_ezra_checking_once
    actor = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: nil)
    people = OrgGraph::CommandHandler.new(actor:)
    OrgGraph::Repository.new.lock_structure(shared: true)
    people.checking_once { people.set_membership(@org[:ezra].id, @org[:platform], **ESPALIA) }
  end

  def remove_ada_as_owner
    OrgGraph::StructureCommandHandler.new(actor: SYSTEM).remove_unit_owner(@org[:platform], @org[:ada].id, effective_on: "2026-02-01")
  end
end
