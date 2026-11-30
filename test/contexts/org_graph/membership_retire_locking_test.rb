# frozen_string_literal: true

require "test_helper"

# A retire and a membership write in the same unit, raced on two connections.
class OrgGraph::MembershipRetireLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  SYSTEM = OrgGraph::Authorization::SYSTEM
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make an add wait for a retire holding the lock, then refuse it" do
    retire, add = race(first: -> { retire_platform }, second: -> { add_ezra })

    assert_equal :committed, retire
    assert_equal "Unit is retired", add
    assert_not ezra_in_platform?
  end

  should "make a retire wait for an add holding its locks, then end the new membership" do
    add, retire = race(first: -> { add_ezra }, second: -> { retire_platform })

    assert_equal [ :committed, :committed ], [ add, retire ]
    assert_not ezra_in_platform?
    assert ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@org[:platform]).retired? }
  end

  should "make a membership confirmation wait for a retire holding the lock, then refuse it as retired" do
    retire, confirm = race(first: -> { retire_platform }, second: -> { confirm_ada })

    assert_equal :committed, retire
    assert_equal "Unit is retired", confirm
  end

  private

  def retire_platform = OrgGraph::StructureCommandHandler.new(actor: SYSTEM).retire_unit(@org[:platform], effective_on: "2026-02-01")
  def add_ezra = OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@org[:ezra].id, @org[:platform], **ESPALIA)

  def confirm_ada
    OrgGraph::CommandHandler.new(actor: SYSTEM).confirm_fact(@org[:ada].id, "membership", unit_id: @org[:platform],
                                                              confirmed_by_id: @org[:brook].id, effective_on: "2026-02-01")
  end

  def ezra_in_platform?
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::Repository.new.load_person(@org[:ezra].id).membership_provider(@org[:platform]).present?
    end
  end
end
