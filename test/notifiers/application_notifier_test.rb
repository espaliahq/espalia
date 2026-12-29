# frozen_string_literal: true

require "test_helper"
require_relative "../support/inbox_test_notifier"

# Exercises the smart-escalation gate on the notifier base via a concrete
# test notifier (bound to :evidence_requested — default in_app + slack on).
class ApplicationNotifierTest < ActiveSupport::TestCase
  include ActionCable::TestHelper

  setup do
    @tenant = create(:tenant)
    @user = create(:user)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user, role: :member) }
  end

  def notification_for(user)
    InboxTestNotifier.with(title: "Hi").deliver(user)
    user.notifications.reload.first
  end

  context "smart escalation" do
    should "wait the escalation delay and gate on unread when in-app is enabled" do
      n = notification_for(@user)

      assert_equal ApplicationNotifier::ESCALATION_DELAY, n.external_wait
      assert n.escalate_external?(:slack), "unread in-app should escalate to slack"

      n.mark_as_read!
      assert_not n.escalate_external?(:slack), "read in-app should suppress the slack ping"
    end

    should "deliver externally immediately when in-app is disabled" do
      @user.update_notification_preference(:evidence_requested, in_app: false, slack: true)
      n = notification_for(@user)

      assert_equal 0, n.external_wait
      assert n.escalate_external?(:slack), "no in-app copy means no duplication — send now"
    end

    should "not escalate when the channel itself is disabled" do
      @user.update_notification_preference(:evidence_requested, slack: false)
      n = notification_for(@user)

      assert_not n.escalate_external?(:slack)
    end
  end

  context "the bell" do
    setup do
      @other = create(:user)
      ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @other, role: :member) }
    end

    should "signal the recipient's own bell once a delivery commits, with nothing of the notification" do
      assert_no_broadcasts(bell(@other)) do
        assert_broadcasts(bell(@user), 1) { InboxTestNotifier.with(title: "Hi").deliver(@user) }
      end
      assert_not_includes broadcasts(bell(@user)).sole, "Hi"
    end

    should "signal no bell for a recipient who turned in-app off" do
      @user.update_notification_preference(:evidence_requested, in_app: false, slack: true)

      assert_no_broadcasts(bell(@user)) { InboxTestNotifier.with(title: "Hi").deliver(@user) }
    end

    should "signal no bell when the delivery rolls back" do
      assert_no_broadcasts(bell(@user)) do
        ApplicationRecord.transaction do
          InboxTestNotifier.with(title: "Hi").deliver(@user)
          raise ActiveRecord::Rollback
        end
      end
    end

    should "report a bell signal that fails, and still deliver" do
      Live::NotificationsChannel.stub(:broadcast_replace, ->(*, **) { raise "cable down" }) do
        assert_error_reported(RuntimeError) { InboxTestNotifier.with(title: "Hi").deliver(@user) }
      end
      assert_equal 1, @user.notifications.count
    end

    should "signal each reader's bell when a notice is refreshed" do
      event = InboxTestNotifier.with(title: "Hi").deliver(@user)

      assert_broadcasts(bell(@other), 1) do
        assert_broadcasts(bell(@user), 1) do
          ApplicationNotifier.refresh(event, params: { title: "Hello" }, recipients: [ @user, @other ])
        end
      end
    end
  end

  private

  def bell(user) = Live::NotificationsChannel.broadcasting_for(user)
end
