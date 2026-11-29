# frozen_string_literal: true

require "test_helper"

class Live::FrameworkEditorsChannelTest < ActionCable::Channel::TestCase
  include LiveChannelHelpers
  include LiveTenantChannelFailures

  QUERIES_PER_MESSAGE = 6

  setup do
    @tenant = create(:tenant)
    @framework = ActsAsTenant.with_tenant(@tenant) { create(:framework_state, tenant: @tenant) }
    @parts = [ @tenant.id, @framework.framework_id ]
    @collaborator = collaborator_in(@tenant, @framework.framework_id, "collaborator")
  end

  should "stream to a collaborator who may suggest" do
    subscribe_as(@collaborator, Live::FrameworkEditorsChannel.signed_name(*@parts))

    assert subscription.confirmed?
    assert_has_stream Live::FrameworkEditorsChannel.stream_name(@parts)
    assert_relayed
  end

  should "stream to a tenant admin" do
    subscribe_as(account_in(@tenant, role: :admin), Live::FrameworkEditorsChannel.signed_name(*@parts))

    assert_relayed
  end

  should "refuse a member who may only view the framework" do
    assert_refuses(account_in(@tenant), Live::FrameworkEditorsChannel.signed_name(*@parts))
    assert_refuses(collaborator_in(@tenant, @framework.framework_id, "viewer"),
      Live::FrameworkEditorsChannel.signed_name(*@parts))
  end

  should "refuse an admin of another tenant holding a valid name" do
    assert_refuses(account_in(create(:tenant), role: :admin), Live::FrameworkEditorsChannel.signed_name(*@parts))
  end

  should "refuse a name it did not sign for this channel" do
    assert_refuses(@collaborator, *foreign_names(@parts),
      Live::FrameworkActivityChannel.signed_name(*@parts))
  end

  should "stop streaming once the collaborator is lowered to viewer" do
    subscribe_as(@collaborator, Live::FrameworkEditorsChannel.signed_name(*@parts))
    ActsAsTenant.with_tenant(@tenant) do
      FrameworkState::Collaborator.find_by!(person_id: person_of(@collaborator, @tenant).id).update!(role: "viewer")
    end

    assert_cut_off
  end

  should "check the rule with a pinned number of queries per message" do
    subscribe_as(@collaborator, Live::FrameworkEditorsChannel.signed_name(*@parts))

    assert_queries_per_message(QUERIES_PER_MESSAGE)
  end

  private

  def entitled_user = @entitled_user ||= @collaborator
  def parts = @parts
  def rights_check = [ FrameworkPolicy, :edit? ]
  def remove_record! = ActsAsTenant.with_tenant(@tenant) { @framework.destroy! }
end
