# frozen_string_literal: true

# Failure cases every tenant channel answers the same way. A test class including
# this defines `entitled_user`, `parts`, `remove_record!` and `rights_check`
# (the policy class and rule the channel asks).
module LiveTenantChannelFailures
  extend ActiveSupport::Concern

  included do
    should "answer a membership with no linked person without an error" do
      user = create(:user)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user:, person: nil) }

      warnings = capture_cable_warnings { subscribe_as(user, channel_class.signed_name(*parts)) }

      assert_empty warnings
      assert(person_less_member_entitled? ? subscription.confirmed? : subscription.rejected?)
    end

    should "refuse a record that no longer exists, without an error" do
      remove_record!

      warnings = capture_cable_warnings { subscribe_as(entitled_user, channel_class.signed_name(*parts)) }

      assert subscription.rejected?
      assert_empty warnings
    end

    should "stop streaming once the record is gone, without an error" do
      subscribe_as(entitled_user, channel_class.signed_name(*parts))
      remove_record!

      assert_empty(capture_cable_warnings { assert_cut_off })
    end

    should "stop streaming once the account is deleted" do
      subscribe_as(entitled_user, channel_class.signed_name(*parts))
      ActsAsTenant.without_tenant { User.find(entitled_user.id).destroy! }

      assert_cut_off
    end

    should "stop streaming a global admin once the flag is cleared" do
      admin = account_in(@tenant)
      ActsAsTenant.without_tenant { set_global_admin!(admin, true) }
      subscribe_as(admin.reload, channel_class.signed_name(*parts))
      assert_relayed

      ActsAsTenant.without_tenant { set_global_admin!(User.find(admin.id), false) }

      assert admin.global_admin?, "the connection's copy of the account still holds the flag"
      assert_cut_off
    end

    should "refuse when the rights check raises, logging only its class" do
      warnings = with_raising_policy do
        capture_cable_warnings { subscribe_as(entitled_user, channel_class.signed_name(*parts)) }
      end

      assert subscription.rejected?
      assert_equal [ "[#{channel_class.name}] Rights check failed: RuntimeError" ], warnings
    end

    should "stop streaming and transmit nothing when the rights check raises mid-stream" do
      subscribe_as(entitled_user, channel_class.signed_name(*parts))

      warnings = with_raising_policy do
        capture_cable_warnings { assert_cut_off }
      end

      assert_equal [ "[#{channel_class.name}] Rights check failed: RuntimeError" ], warnings
    end
  end

  private

  def channel_class = self.class.channel_class

  def set_global_admin!(user, value)
    user.global_admin_source = "console"
    user.update!(global_admin: value)
  end

  def person_less_member_entitled? = false

  def with_raising_policy(&)
    policy, rule = rights_check
    raising = Object.new.tap { |answer| answer.define_singleton_method(rule) { raise "secret detail" } }
    policy.stub(:new, ->(*) { raising }, &)
  end

  def capture_cable_warnings
    lines = []
    Rails.logger.stub(:warn, ->(message) { lines << message }) { yield }
    lines
  end
end
