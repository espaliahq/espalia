# frozen_string_literal: true

require "test_helper"

class ApplicationCable::DisconnectNonmembersTest < ActiveSupport::TestCase
  include ActionCable::TestHelper
  include ForgottenMembershipHelpers

  setup do
    @tenant = create(:tenant)
    @account = create(:user)
    @membership = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @account) }
  end

  should "close the connections of an account whose last membership was forgotten" do
    assert_broadcasts(disconnects, 1) { forget_membership!(@membership) }
  end

  should "keep the connections of an account that still belongs to another tenant" do
    other = create(:tenant)
    ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, user: @account) }

    assert_no_broadcasts(disconnects) { forget_membership!(@membership) }
  end

  should "close the connections of an account whose last membership was deleted" do
    assert_broadcasts(disconnects, 1) { ActsAsTenant.without_tenant { @membership.destroy! } }
  end

  should "close the connections of an account deleted with its memberships" do
    assert_broadcasts(disconnects, 1) { ActsAsTenant.without_tenant { @account.destroy! } }
  end

  should "close nothing when the forgetting rolls back" do
    assert_no_broadcasts(disconnects) do
      ActiveRecord::Base.transaction(requires_new: true) do
        forget_membership!(@membership)
        raise ActiveRecord::Rollback
      end
    end
  end

  should "log a failed disconnect and still forget" do
    failing = Object.new.tap { |o| o.define_singleton_method(:where) { |**| raise IOError } }
    logged = capture_warnings do
      ActionCable.server.stub(:remote_connections, failing) { forget_membership!(@membership) }
    end

    assert_nil TenantUser.unscoped.find(@membership.id).user_id
    assert_includes logged, "Disconnect failed: IOError"
  end

  private

  def disconnects = "action_cable/#{@account.to_gid_param}"

  def capture_warnings
    lines = []
    Rails.logger.stub(:warn, ->(message) { lines << message }) { yield }
    lines.join("\n")
  end
end
