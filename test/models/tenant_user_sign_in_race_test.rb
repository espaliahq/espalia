# frozen_string_literal: true

require "test_helper"

# Two first sign-ins of the same account at once, each on its own connection.
class TenantUserSignInRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @tenant_user = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: nil) }
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "end with one person, recorded once and linked once" do
    sign_in = -> { TenantUser.find(@tenant_user.id).ensure_person! }

    outcome = race(first: sign_in, second: sign_in)

    assert_equal [ :committed, :committed ], outcome
    person = Person.unscoped.where(tenant_id: @tenant.id, email: @tenant_user.user.email).sole
    assert_equal person.id, TenantUser.unscoped.find(@tenant_user.id).person_id
    assert_equal 1, events(EventStreamNaming.tenant_account_grants_stream(tenant: @tenant)).count { it.is_a?(AccountGrants::Events::AccountLinkedToPerson) }
    assert_equal 1, events(EventStreamNaming.person_stream(person.id, tenant: @tenant)).count { it.is_a?(OrgGraph::Events::PersonRecorded) }
  end

  private

  def events(stream) = Rails.configuration.event_store.read.stream(stream).to_a
end
