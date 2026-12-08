# frozen_string_literal: true

require "test_helper"

# A first sign-in racing a transaction that holds the tenant's row for key
# share, as any insert of a row referencing the tenant does, and then asks for
# the structure's lock. Each runs on its own connection.
class TenantUserKeyShareRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  module PauseOnceStructureHeld
    def lock_structure(...)
      super.tap { TwoConnectionRace::Midway.reached!(:sign_in_structure_held) }
    end
  end
  OrgGraph::Repository.prepend(PauseOnceStructureHeld)

  setup do
    @tenant = create(:tenant)
    @tenant_user = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: nil) }
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "link a person while a transaction holding the tenant's row for key share waits on the structure" do
    outcome = race_midway(
      first: -> { TenantUser.find(@tenant_user.id).ensure_person! },
      second: lambda {
        Tenant.where(id: @tenant.id).lock("FOR KEY SHARE").pick(:id)
        OrgGraph::Repository.new.lock_structure
      },
      at: :sign_in_structure_held
    )

    assert_equal [ :committed, :committed ], outcome
    assert_predicate TenantUser.unscoped.find(@tenant_user.id).person_id, :present?
  end
end
