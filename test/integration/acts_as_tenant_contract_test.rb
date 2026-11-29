# frozen_string_literal: true

require "test_helper"

# The acts_as_tenant behaviour that tenant separation rests on, stated once so an
# upgrade that changes any of it fails here by name, not by accident elsewhere.
class ActsAsTenantContractTest < ActiveSupport::TestCase
  setup do
    @a = create(:tenant)
    @b = create(:tenant)
    @alice = ActsAsTenant.with_tenant(@a) { create(:person, tenant: @a, name: "Alice") }
    @bob = ActsAsTenant.with_tenant(@b) { create(:person, tenant: @b, name: "Bob") }
  end

  context "a read under a tenant" do
    should "return only that tenant's rows" do
      ActsAsTenant.with_tenant(@a) { assert_equal [ @alice.id ], Person.where(id: [ @alice.id, @bob.id ]).pluck(:id) }
    end

    should "find nothing by id for another tenant's row" do
      ActsAsTenant.with_tenant(@a) do
        assert_nil Person.find_by(id: @bob.id)
        assert_raises(ActiveRecord::RecordNotFound) { Person.find(@bob.id) }
      end
    end

    should "leave another tenant's rows out of a has_many" do
      Person.unscoped.where(id: @bob.id).update_all(manager_id: @alice.id)

      ActsAsTenant.with_tenant(@a) { assert_empty @alice.direct_reports.reload }
    end
  end

  context "a read with no tenant set" do
    # require_tenant is off, so an unset tenant applies no scope at all.
    should "return every tenant's rows" do
      assert_nil ActsAsTenant.current_tenant
      assert_equal [ @alice.id, @bob.id ].sort, Person.where(id: [ @alice.id, @bob.id ]).pluck(:id).sort
    end
  end

  context "a write under a tenant" do
    # The library behaviour we rely on: a record created under tenant A lands in A,
    # whatever tenant it was given, because 1.0's create callback overwrites tenant_id.
    # If an upgrade fails this, decide what the app wants, then fix the factories and
    # callers that build a record for a tenant other than the current one.
    should "put a record given another tenant's id into the current tenant" do
      person = ActsAsTenant.with_tenant(@a) { create(:person, tenant: @b, name: "Carol") }

      assert_equal @a.id, person.reload.tenant_id
    end

    should "raise when a saved record's tenant is set to another tenant" do
      ActsAsTenant.with_tenant(@a) do
        assert_raises(ActsAsTenant::Errors::TenantIsImmutable) { @alice.tenant_id = @b.id }
        assert_raises(ActsAsTenant::Errors::TenantIsImmutable) { @alice.reload.tenant = @b }
      end
    end

    should "hold a user unique within a tenant, not across tenants" do
      user = create(:user)
      ActsAsTenant.with_tenant(@a) { create(:tenant_user, tenant: @a, user:) }

      ActsAsTenant.with_tenant(@b) { assert build(:tenant_user, tenant: @b, user:).valid? }
      ActsAsTenant.with_tenant(@a) do
        duplicate = build(:tenant_user, tenant: @a, user:)

        assert_not duplicate.valid?
        assert_includes duplicate.errors.details[:user_id].pluck(:error), :taken
      end
    end
  end

  context "with_tenant" do
    should "restore the outer tenant on return and on raise" do
      ActsAsTenant.with_tenant(@a) do
        ActsAsTenant.with_tenant(@b) { assert_equal @b, ActsAsTenant.current_tenant }
        assert_equal @a, ActsAsTenant.current_tenant

        assert_raises(RuntimeError) { ActsAsTenant.with_tenant(@b) { raise "boom" } }
        assert_equal @a, ActsAsTenant.current_tenant
      end
      assert_nil ActsAsTenant.current_tenant
    end
  end

  context "without_tenant" do
    should "see every tenant inside a tenant's block, then restore it" do
      ActsAsTenant.with_tenant(@a) do
        seen = ActsAsTenant.without_tenant do
          assert ActsAsTenant.unscoped?
          Person.where(id: [ @alice.id, @bob.id ]).pluck(:id)
        end

        assert_equal [ @alice.id, @bob.id ].sort, seen.sort
        assert_not ActsAsTenant.unscoped?
        assert_equal @a, ActsAsTenant.current_tenant
        assert_equal [ @alice.id ], Person.where(id: [ @alice.id, @bob.id ]).pluck(:id)
      end
    end

    should "restore the tenant and the unscoped flag on raise" do
      ActsAsTenant.with_tenant(@a) do
        assert_raises(RuntimeError) { ActsAsTenant.without_tenant { raise "boom" } }

        assert_equal @a, ActsAsTenant.current_tenant
        assert_not ActsAsTenant.unscoped?
      end
    end
  end

  context "unscoped" do
    should "drop the tenant scope under a tenant" do
      ActsAsTenant.with_tenant(@a) do
        assert_equal [ @alice.id, @bob.id ].sort, Person.unscoped.where(id: [ @alice.id, @bob.id ]).pluck(:id).sort
      end
    end
  end

  class ProbeJob < ApplicationJob
    def perform; end
  end

  context "a job" do
    should "run under the tenant it was enqueued under" do
      data = ActsAsTenant.with_tenant(@a) { ProbeJob.new.serialize }

      assert_nil ActsAsTenant.current_tenant
      ActiveJob::Base.deserialize(data)
      assert_equal @a, ActsAsTenant.current_tenant
    end

    should "run with no tenant when it was enqueued with none" do
      data = ProbeJob.new.serialize

      ActsAsTenant.current_tenant = @b
      ActiveJob::Base.deserialize(data)
      assert_nil ActsAsTenant.current_tenant
    end
  end
end
