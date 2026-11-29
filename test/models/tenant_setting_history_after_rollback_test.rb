# frozen_string_literal: true

require "test_helper"

# Without the wrapping test transaction, a rolled-back save is a real top-level
# rollback, which is where Rails puts the assigned values back on the instance.
class TenantSettingHistoryAfterRollbackTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @tenants = []
    @users = []
  end

  teardown do
    @tenants.each do |tenant|
      TenantUser.unscoped.where(tenant_id: tenant.id).delete_all
      TenantSettingChange.unscoped.where(tenant_id: tenant.id).delete_all
      Tenant.where(id: tenant.id).delete_all
    end
    User.where(id: @users).delete_all
  end

  def fresh_tenant
    create(:tenant, time_zone: "UTC").tap { @tenants << it }.tap { @seen = [ stored(it) ] }
  end

  def stored(tenant)
    saved = Tenant.find(tenant.id)
    { "time_zone" => saved.time_zone, "min_group_size" => saved.comparison_config.min_group_size.to_s }
  end

  def smallest_group(tenant, size)
    config = tenant.comparison_config.dup
    config.min_group_size = size
    tenant.update!(comparison_config: config)
  end

  def save_something_else(tenant)
    tenant.update!(name: "Renamed #{SecureRandom.hex(2)}")
    @seen << stored(tenant)
  end

  def assert_history_agrees_with_stored(tenant)
    rows = TenantSettingChange.unscoped.where(tenant_id: tenant.id).order(:changed_at, :id).pluck(:setting, :value)
    history = rows.group_by(&:first).transform_values { it.map(&:last) }

    assert_equal stored(tenant), history.transform_values(&:last)
    history.each do |setting, values|
      assert_empty values - @seen.map { it[setting] }, "#{setting} history holds a value the tenant never stored"
    end
  end

  def failing_history(tenant)
    def tenant.record_setting_changes = raise(ActiveRecord::StatementInvalid, "history write failed")
    yield
  rescue ActiveRecord::StatementInvalid
    nil
  ensure
    tenant.singleton_class.remove_method(:record_setting_changes)
  end

  context "a tenant saved again after a rolled-back settings save" do
    should "record what it stores after a zone change rolls back" do
      tenant = fresh_tenant
      Tenant.transaction do
        tenant.update!(time_zone: "Europe/Paris")
        raise ActiveRecord::Rollback
      end
      save_something_else(tenant)

      assert_history_agrees_with_stored(tenant)
    end

    should "record what it stores after a group size change rolls back" do
      tenant = fresh_tenant
      Tenant.transaction do
        smallest_group(tenant, 7)
        raise ActiveRecord::Rollback
      end
      save_something_else(tenant)

      assert_history_agrees_with_stored(tenant)
    end

    should "record what it stores after a later statement fails the transaction" do
      tenant = fresh_tenant
      assert_raises(ActiveRecord::StatementInvalid) do
        Tenant.transaction do
          tenant.update!(time_zone: "Europe/Paris")
          smallest_group(tenant, 7)
          Tenant.connection.execute("SELECT 1/0")
        end
      end
      save_something_else(tenant)

      assert_history_agrees_with_stored(tenant)
    end

    should "record what it stores after the history write fails under each operation" do
      user = create(:user).tap { @users << it.id }
      tenant = fresh_tenant
      tenant_user = ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, user:, role: :admin) }
      context = AuthorizationContext.new(user:, tenant_user:, person: nil)

      ActsAsTenant.with_tenant(tenant) do
        failing_history(tenant) { Operations::Tenants::SetTimeZone.call(context:, params: { time_zone: "Europe/Paris" }) }
        save_something_else(tenant)
        assert_history_agrees_with_stored(tenant)

        failing_history(tenant) { Operations::Tenants::UpdateComparisons.call(context:, params: { min_group_size: 7 }) }
        save_something_else(tenant)
        assert_history_agrees_with_stored(tenant)
      end
    end
  end
end
