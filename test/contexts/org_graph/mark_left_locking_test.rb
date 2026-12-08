# frozen_string_literal: true

require "test_helper"

# Two leavings marked at once, on two connections, each of one of the
# organisation's two admins, by two platform admins: an editor can't mark an
# admin, and a tenant admin marking one is an admin the leavings leave. Then
# a leaving beside a role change, in both orders, including one that makes
# the member leaving the only admin.
class OrgGraph::MarkLeftLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admins = %w[first second].map do |name|
        create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, email: "#{name}@example.com"))
      end
      @markers = 2.times.map do
        create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant),
                             user: create(:user, global_admin: true))
      end
    end
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make the second leaving wait for the first, then refuse it as it would leave no admin" do
    results = race(first: -> { mark_left(0) }, second: -> { mark_left(1) })

    assert_equal [ :committed, "This would leave the organisation with no admin. Make someone else an admin first" ], results
    assert_equal %w[inactive active], @admins.map { it.person.reload.status }
  end

  should "refuse the second of two tenant admins marking each other, as its own access has ended, and keep one admin" do
    refusal = nil
    second = lambda do
      mark_left(0, by: @admins[1])
    rescue OrgGraph::Authorization::Refused => e
      refusal = e.message
    end
    race(first: -> { mark_left(1, by: @admins[0]) }, second:)

    assert_equal "Only a tenant admin or an Org Graph editor can change the providers or people's facts", refusal
    assert_equal %w[active inactive], @admins.map { it.person.reload.status }
  end

  context "beside a role change demoting the other admin" do
    should "make the leaving wait for the demotion, then refuse it and write no leaving" do
      results = race(first: -> { demote(0) }, second: -> { mark_left(1) })

      assert_equal [ :committed, "This would leave the organisation with no admin. Make someone else an admin first" ], results
      assert_one_admin_left(roles: %w[member admin], statuses: %w[active active])
      assert_empty status_events(1)
    end

    should "make the demotion wait for the leaving, then refuse it" do
      results = race(first: -> { mark_left(1) }, second: -> { demote(0) })

      assert_equal [ :committed, "the organisation must keep an admin" ], results
      assert_one_admin_left(roles: %w[admin admin], statuses: %w[active inactive])
    end
  end

  context "beside a role change that makes the member leaving the only admin" do
    setup { @admins[1].update_columns(role: "member") }

    should "make the leaving wait for the swap, then refuse it and write no leaving" do
      results = race(first: -> { swap_admin }, second: -> { mark_left(1) })

      assert_equal [ :committed, "This would leave the organisation with no admin. Make someone else an admin first" ], results
      assert_one_admin_left(roles: %w[member admin], statuses: %w[active active])
      assert_empty status_events(1)
    end

    should "make the swap wait for the leaving, then refuse it" do
      results = race(first: -> { mark_left(1) }, second: -> { swap_admin })

      assert_equal [ :committed, "the organisation must keep an admin" ], results
      assert_one_admin_left(roles: %w[admin member], statuses: %w[active inactive])
    end
  end

  private

  def demote(index)
    AccountGrants::CommandHandler.new.set_role(@admins[index], "member")
  rescue AccountGrants::Aggregate::LastAdmin => e
    raise e.message
  end

  def swap_admin
    handler = AccountGrants::CommandHandler.new
    handler.set_role(@admins[1], "admin")
    handler.set_role(@admins[0], "member")
  rescue AccountGrants::Aggregate::LastAdmin => e
    raise e.message
  end

  def assert_one_admin_left(roles:, statuses:)
    assert_equal roles, @admins.map { it.reload.role }
    assert_equal statuses, @admins.map { it.person.reload.status }
    assert ActsAsTenant.with_tenant(@tenant) { TenantUser.admitted_admins.exists? }
  end

  def status_events(index)
    ActsAsTenant.with_tenant(@tenant) do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@admins[index].person.id))
           .of_type([ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]).to_a
    end
  end

  def mark_left(index, by: @markers[index])
    marker = by
    OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: marker.user, tenant_user: marker, person: marker.person))
                            .mark_left(@admins[index].person.id, effective_on: Date.current)
  end
end
