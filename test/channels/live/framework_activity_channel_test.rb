# frozen_string_literal: true

require "test_helper"

class Live::FrameworkActivityChannelTest < ActionCable::Channel::TestCase
  include LiveChannelHelpers
  include LiveTenantChannelFailures

  QUERIES_PER_MESSAGE = 6

  setup do
    @tenant = create(:tenant)
    @framework = ActsAsTenant.with_tenant(@tenant) { create(:framework_state, tenant: @tenant) }
    @parts = [ @tenant.id, @framework.framework_id ]
    @member = collaborator_in(@tenant, @framework.framework_id, "collaborator")
  end

  should "stream to a collaborator who may suggest" do
    subscribe_as(@member, Live::FrameworkActivityChannel.signed_name(*@parts))

    assert subscription.confirmed?
    assert_has_stream Live::FrameworkActivityChannel.stream_name(@parts)
    assert_relayed
  end

  should "stream to a tenant admin" do
    subscribe_as(account_in(@tenant, role: :admin), Live::FrameworkActivityChannel.signed_name(*@parts))

    assert_relayed
  end

  should "refuse a member who may only view the framework" do
    assert_refuses(account_in(@tenant), Live::FrameworkActivityChannel.signed_name(*@parts))
    assert_refuses(collaborator_in(@tenant, @framework.framework_id, "viewer"),
      Live::FrameworkActivityChannel.signed_name(*@parts))
  end

  should "refuse an admin of another tenant holding a valid name" do
    assert_refuses(account_in(create(:tenant), role: :admin), Live::FrameworkActivityChannel.signed_name(*@parts))
  end

  should "refuse a name for a framework of another tenant" do
    other = create(:tenant)
    framework = ActsAsTenant.with_tenant(other) { create(:framework_state, tenant: other) }

    assert_refuses(@member, Live::FrameworkActivityChannel.signed_name(@tenant.id, framework.framework_id))
  end

  should "refuse a name it did not sign for this channel" do
    assert_refuses(@member, *foreign_names(@parts))
  end

  should "stop streaming once the membership is removed" do
    subscribe_as(@member, Live::FrameworkActivityChannel.signed_name(*@parts))
    ActsAsTenant.without_tenant { @member.tenant_users.find_by!(tenant: @tenant).destroy! }

    assert_cut_off
  end

  should "stop streaming once the collaborator is removed from the framework" do
    subscribe_as(@member, Live::FrameworkActivityChannel.signed_name(*@parts))
    ActsAsTenant.with_tenant(@tenant) do
      FrameworkState::Collaborator.find_by!(person_id: person_of(@member, @tenant).id).destroy!
    end

    assert_cut_off
  end

  should "check the rule with a pinned number of queries per message" do
    subscribe_as(@member, Live::FrameworkActivityChannel.signed_name(*@parts))

    assert_queries_per_message(QUERIES_PER_MESSAGE)
  end

  should "reach a member when a projection runs outside any request" do
    subscribe_as(@member, Live::FrameworkActivityChannel.signed_name(*@parts))
    sent = []

    assert_nil ActsAsTenant.current_tenant
    Turbo::StreamsChannel.stub(:broadcast_replace_to, ->(name, **) { sent << name }) do
      Live::FrameworkActivityChannel.broadcast_replace(*@parts, target: "x", html: "")
    end

    assert_has_stream sent.sole
  end

  should "fail loudly when a broadcast has no tenant" do
    assert_raises(Live::Channel::UnnamedStream) do
      Live::FrameworkActivityChannel.broadcast_replace(nil, @framework.framework_id, target: "x", html: "")
    end
  end

  private

  def entitled_user = @member
  def parts = @parts
  def rights_check = [ FrameworkPolicy, :view_suggestions? ]
  def remove_record! = ActsAsTenant.with_tenant(@tenant) { @framework.destroy! }
end
