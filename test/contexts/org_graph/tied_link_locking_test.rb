# frozen_string_literal: true

require "test_helper"

# A membership tied to someone given a person on one connection while that
# someone is marked left on another.
class OrgGraph::TiedLinkLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @marker = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant),
                                     user: create(:user, global_admin: true))
      @leaver = create(:person, tenant: @tenant)
      @tied = create(:tenant_user, tenant: @tenant, person: nil, user: create(:user, email: "moved@example.com"))
    end
    @tied.update_columns(tied_person_id: @leaver.id)
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make the link wait for the leaving, then give the membership no person" do
    results = race(first: -> { mark_left }, second: -> { TenantUser.find(@tied.id).ensure_person! })

    assert_equal %i[committed committed], results
    assert_equal "inactive", @leaver.reload.status
    assert_nil @tied.reload.person_id
    assert_not Person.unscoped.exists?(tenant_id: @tenant.id, email: "moved@example.com")
  end

  should "read the tie again under the lock when the loaded row predates it" do
    stale = TenantUser.find(@tied.id)
    stale.tied_person_id = nil
    stale.clear_attribute_changes(%i[tied_person_id])

    results = race(first: -> { mark_left }, second: -> { stale.ensure_person! })

    assert_equal %i[committed committed], results
    assert_nil @tied.reload.person_id
  end

  private

  def mark_left
    OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: @marker.user, tenant_user: @marker, person: @marker.person))
                            .mark_left(@leaver.id, effective_on: Date.current)
  end
end
