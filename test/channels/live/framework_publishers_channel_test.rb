# frozen_string_literal: true

require "test_helper"

class Live::FrameworkPublishersChannelTest < ActionCable::Channel::TestCase
  include LiveChannelHelpers
  include LiveTenantChannelFailures

  QUERIES_PER_MESSAGE = 6

  setup do
    @tenant = create(:tenant)
    @framework = ActsAsTenant.with_tenant(@tenant) { create(:framework_state, tenant: @tenant) }
    @parts = [ @tenant.id, @framework.framework_id ]
    @editor = collaborator_in(@tenant, @framework.framework_id, "editor")
  end

  should "stream to an editor" do
    subscribe_as(@editor, Live::FrameworkPublishersChannel.signed_name(*@parts))

    assert subscription.confirmed?
    assert_has_stream Live::FrameworkPublishersChannel.stream_name(@parts)
    assert_relayed
  end

  should "refuse a collaborator who may suggest but not publish" do
    assert_refuses(collaborator_in(@tenant, @framework.framework_id, "collaborator"),
      Live::FrameworkPublishersChannel.signed_name(*@parts))
  end

  should "refuse an admin of another tenant holding a valid name" do
    assert_refuses(account_in(create(:tenant), role: :admin), Live::FrameworkPublishersChannel.signed_name(*@parts))
  end

  should "refuse a name it did not sign for this channel" do
    assert_refuses(@editor, *foreign_names(@parts), Live::FrameworkEditorsChannel.signed_name(*@parts))
  end

  should "stop streaming once the editor is lowered to collaborator" do
    subscribe_as(@editor, Live::FrameworkPublishersChannel.signed_name(*@parts))
    ActsAsTenant.with_tenant(@tenant) do
      FrameworkState::Collaborator.find_by!(person_id: person_of(@editor, @tenant).id).update!(role: "collaborator")
    end

    assert_cut_off
  end

  should "check the rule with a pinned number of queries per message" do
    subscribe_as(@editor, Live::FrameworkPublishersChannel.signed_name(*@parts))

    assert_queries_per_message(QUERIES_PER_MESSAGE)
  end

  private

  def entitled_user = @entitled_user ||= @editor
  def parts = @parts
  def rights_check = [ FrameworkPolicy, :publish? ]
  def remove_record! = ActsAsTenant.with_tenant(@tenant) { @framework.destroy! }
end
