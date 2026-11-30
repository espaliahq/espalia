# frozen_string_literal: true

require "test_helper"

class OrgGraph::CheckingOnceTest < ActiveSupport::TestCase
  include OrgGraphFixture

  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @org = build_org_graph(@tenant)
    @admin = create(:tenant_user, tenant: @tenant, role: :admin)
    @actor = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: nil)
    @people = OrgGraph::CommandHandler.new(actor: @actor)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "build its one policy from the caller as the database holds them, not as the handler was given them" do
    hold_structure_lock
    demote_admin

    assert_raises(OrgGraph::Authorization::Refused) { @people.checking_once { add_ezra } }
    assert_not ezra_in_platform?
  end

  should "refuse to run outside a transaction, where no lock is held" do
    ActiveRecord::Base.connection.stub(:transaction_open?, false) do
      error = assert_raises(RuntimeError) { @people.checking_once { add_ezra } }
      assert_match "inside the transaction", error.message
    end
  end

  should "check the next command again once a block has raised" do
    hold_structure_lock
    assert_raises(RuntimeError) { @people.checking_once { raise "stopped partway" } }
    demote_admin

    assert_raises(OrgGraph::Authorization::Refused) { add_ezra }
  end

  should "read the caller once however deeply it nests" do
    hold_structure_lock
    rereads = counting_rereads { @people.checking_once { @people.checking_once { add_ezra } } }

    assert_equal 1, rereads
    assert ezra_in_platform?
  end

  # Building the graph took this tenant's structure lock for the test's whole
  # transaction, so these turn to a tenant whose structure it never touched.
  should "refuse inside a transaction that holds no lock on the structure" do
    ActsAsTenant.current_tenant = create(:tenant)

    error = assert_raises(RuntimeError) { @people.checking_once { flunk "the block ran" } }
    assert_match "holds the structure's lock", error.message
  end

  should "refuse a transaction that holds only a person's lock" do
    ActsAsTenant.current_tenant = create(:tenant)
    OrgGraph::Repository.new.lock_person(@org[:ezra].id)

    assert_raises(RuntimeError) { @people.checking_once { flunk "the block ran" } }
  end

  [ true, false ].each do |shared|
    should "run under the structure's lock held #{shared ? 'shared' : 'exclusively'}" do
      hold_structure_lock(shared:)

      @people.checking_once { add_ezra }

      assert ezra_in_platform?
    end
  end

  should "keep the reread caller's policy for a reading inside it" do
    hold_structure_lock
    @people.send(:reading) { nil }
    demote_admin

    assert_raises(OrgGraph::Authorization::Refused) { @people.checking_once { @people.send(:reading) { add_ezra } } }
    assert_not ezra_in_platform?
  end

  private

  # Held until the test's transaction rolls back.
  def hold_structure_lock(shared: true) = OrgGraph::Repository.new.lock_structure(shared:)

  def add_ezra = @people.set_membership(@org[:ezra].id, @org[:platform], **ESPALIA)

  def ezra_in_platform? = OrgGraph::Repository.new.load_person(@org[:ezra].id).membership_provider(@org[:platform]).present?

  # Leaves the handler's copy of the account an admin, as a request still holding it would.
  def demote_admin = TenantUser.where(id: @admin.id).update_all(role: "member")

  def counting_rereads
    rereads = 0
    reread = @actor.method(:reread)
    @actor.stub(:reread, -> { rereads += 1; reread.call }) { yield }
    rereads
  end
end
