# frozen_string_literal: true

require "test_helper"

# Two leavings marked at once, on two connections, each of one of the
# organisation's two admins, by two platform admins: an editor can't mark an
# admin, and a tenant admin marking one is an admin the leavings leave.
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

  private

  def mark_left(index, by: @markers[index])
    marker = by
    OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: marker.user, tenant_user: marker, person: marker.person))
                            .mark_left(@admins[index].person.id, effective_on: Date.current)
  end
end
