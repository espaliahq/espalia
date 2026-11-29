# frozen_string_literal: true

require "test_helper"

class Live::NotificationsChannelTest < ActionCable::Channel::TestCase
  include LiveChannelHelpers
  include ForgottenMembershipHelpers

  QUERIES_PER_MESSAGE = 2

  setup do
    @tenant = create(:tenant)
    @account = account_in(@tenant)
  end

  should "stream an account its own bell" do
    subscribe_as(@account, Live::NotificationsChannel.signed_name(@account))

    assert subscription.confirmed?
    assert_has_stream Live::NotificationsChannel.stream_name([ @account.to_gid_param ])
    assert_relayed
  end

  should "refuse another account's bell, even to an admin" do
    assert_refuses(account_in(@tenant, role: :admin), Live::NotificationsChannel.signed_name(@account))
  end

  should "refuse a name it did not sign for this channel" do
    assert_refuses(@account, *foreign_names([ @account.to_gid_param ]))
  end

  should "stop streaming once the last membership is forgotten" do
    subscribe_as(@account, Live::NotificationsChannel.signed_name(@account))
    forget_membership!(ActsAsTenant.without_tenant { @account.tenant_users.sole })

    assert_cut_off
  end

  should "stop streaming once the account is deleted" do
    subscribe_as(@account, Live::NotificationsChannel.signed_name(@account))
    ActsAsTenant.without_tenant { User.find(@account.id).destroy! }

    assert_cut_off
  end

  should "check the rule with a pinned number of queries per message" do
    subscribe_as(@account, Live::NotificationsChannel.signed_name(@account))

    assert_queries_per_message(QUERIES_PER_MESSAGE)
  end
end
