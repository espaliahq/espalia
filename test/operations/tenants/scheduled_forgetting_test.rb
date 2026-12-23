# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class Operations::Tenants::ScheduledForgettingTest < ActiveSupport::TestCase
  include RebuildLock

  PROVENANCE = { provider: "espalia", effective_on: "2020-01-01" }.freeze

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @leaver = create(:person, tenant: @tenant)
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.sync_person(@leaver.id, **PROVENANCE, employment_status: "employed")
      handler.sync_person(@leaver.id, **PROVENANCE, employment_status: "left", left_on: "2010-01-01")
    end
  end

  def as(role)
    tenant_user = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role:) }
    AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
  end

  def call(operation, context: as(:admin), **params)
    ActsAsTenant.with_tenant(@tenant) { operation.call(context:, params:) }
  end

  def config = TenantRetentionSetting.for(@tenant)

  def move_leaving_earlier
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .sync_person(@leaver.id, provider: "espalia", effective_on: "2020-02-01", employment_status: "left", left_on: "2009-01-01")
    end
  end

  context "the dry run" do
    should "count who is due, by id, and erase nobody" do
      result = call(Operations::Tenants::ForgettingDryRun)

      assert_equal({ tenant_id: @tenant.id, retention_years: 7, count: 1, held_back: 0, person_ids: [ @leaver.id ],
                     moved_earlier: [] }, result)
      assert_not @leaver.reload.forgotten?
    end

    should "count a leaver holding the only admin account as held back, without their id" do
      account = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: @leaver, role: :admin) }
      context = AuthorizationContext.new(user: account.user, tenant_user: account, person: @leaver)

      result = call(Operations::Tenants::ForgettingDryRun, context:)

      assert_equal({ count: 0, held_back: 1, person_ids: [] }, result.slice(:count, :held_back, :person_ids))
    end

    should "report the stream's period, whatever a retired JSON key says" do
      Tenant.where(id: @tenant.id).update_all(%(org_graph_config = '{"retention_years": 3}'))

      assert_equal 7, call(Operations::Tenants::ForgettingDryRun)[:retention_years]
    end

    should "refuse without the forgetting key" do
      OrgGraph::Forgetting.stub(:key, nil) do
        assert_raises(Operations::Base::ParameterError) { call(Operations::Tenants::ForgettingDryRun) }
      end
    end

    should "refuse anyone but a tenant admin" do
      assert_raises(Pundit::NotAuthorizedError) { call(Operations::Tenants::ForgettingDryRun, context: as(:member)) }
    end

    should "list a leaver whose leaving date was moved earlier in Espalia, with both dates" do
      move_leaving_earlier

      result = call(Operations::Tenants::ForgettingDryRun)

      assert_equal [ { person_id: @leaver.id, left_on: Date.new(2009, 1, 1), moved_from: Date.new(2010, 1, 1) } ],
                   result[:moved_earlier]
    end

    should "give a caller who can't run the dry run nothing about a moved leaving" do
      move_leaving_earlier
      result = nil

      assert_raises(Pundit::NotAuthorizedError) { result = call(Operations::Tenants::ForgettingDryRun, context: as(:member)) }
      assert_nil result
    end

    should "leave out a moved leaver it holds back" do
      move_leaving_earlier
      account = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, person: @leaver, role: :admin) }
      context = AuthorizationContext.new(user: account.user, tenant_user: account, person: @leaver)

      assert_empty call(Operations::Tenants::ForgettingDryRun, context:)[:moved_earlier]
    end
  end

  context "turning the schedule on" do
    should "take the count while History is rebuilt, since it doesn't read the moved dates" do
      while_rebuilding(@tenant, OrgGraph::Projections::History) do
        call(Operations::Tenants::EnableScheduledForgetting, confirm_count: 1)
      end

      assert config.scheduled_forgetting
    end

    should "count while History is rebuilt, saying the moved dates couldn't be checked" do
      result = while_rebuilding(@tenant, OrgGraph::Projections::History) { call(Operations::Tenants::ForgettingDryRun) }

      assert_equal 1, result[:count]
      assert_nil result[:moved_earlier]
    end

    should "need the count the dry run gives, and record when it was turned on" do
      admin = as(:admin)
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::Tenants::EnableScheduledForgetting, context: admin, confirm_count: 0)
      end
      assert_not config.scheduled_forgetting

      result = call(Operations::Tenants::EnableScheduledForgetting, context: admin, confirm_count: 1)

      assert_equal({ tenant_id: @tenant.id, scheduled_forgetting: true, confirmed_count: 1 }, result)
      assert config.scheduled_forgetting
      assert_not_nil config.enabled_at
      assert_not @leaver.reload.forgotten?
    end

    should "refuse without the forgetting key" do
      OrgGraph::Forgetting.stub(:key, nil) do
        assert_raises(Operations::Base::ParameterError) do
          call(Operations::Tenants::EnableScheduledForgetting, confirm_count: 1)
        end
      end
      assert_not config.scheduled_forgetting
    end

    should "count under the retention period saved now, not the one the request loaded" do
      TenantSettings::CommandHandler.new(Tenant.find(@tenant.id)).set_retention_period(30)

      assert_raises(Operations::Base::ParameterError) do
        call(Operations::Tenants::EnableScheduledForgetting, confirm_count: 1)
      end
      assert_not config.scheduled_forgetting
    end

    should "refuse while the tenant keeps leavers for ever" do
      TenantSettings::CommandHandler.new(@tenant).set_retention_period(nil)

      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::Tenants::EnableScheduledForgetting, confirm_count: 0)
      end
      assert_match "set to never", error.message
    end

    should "refuse anyone but a tenant admin" do
      assert_raises(Pundit::NotAuthorizedError) do
        call(Operations::Tenants::EnableScheduledForgetting, context: as(:member), confirm_count: 1)
      end
    end
  end

  context "turning the schedule off" do
    should "stop the schedule and forget who turned it on" do
      call(Operations::Tenants::EnableScheduledForgetting, confirm_count: 1)

      assert_equal({ tenant_id: @tenant.id, scheduled_forgetting: false },
        call(Operations::Tenants::DisableScheduledForgetting))
      assert_not config.scheduled_forgetting
      assert_nil config.enabled_by_id
    end

    should "refuse anyone but a tenant admin" do
      assert_raises(Pundit::NotAuthorizedError) do
        call(Operations::Tenants::DisableScheduledForgetting, context: as(:member))
      end
    end
  end
end
