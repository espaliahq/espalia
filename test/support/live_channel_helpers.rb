# frozen_string_literal: true

# Shared setup for the Live channel tests. ChannelStub ignores stream callbacks, so a
# test drives the per-message check by calling the channel's relay itself.
module LiveChannelHelpers
  MESSAGE = { "html" => "<div></div>" }.freeze

  private

  def account_in(tenant, role: :member)
    user = create(:user)
    ActsAsTenant.with_tenant(tenant) do
      person = create(:person, tenant:)
      create(:tenant_user, tenant:, user:, person:, role:)
    end
    user
  end

  def collaborator_in(tenant, framework_id, role)
    account_in(tenant).tap do |user|
      ActsAsTenant.with_tenant(tenant) do
        create(:framework_collaborator, tenant:, framework_id:, person_id: person_of(user, tenant).id, role:)
      end
    end
  end

  def person_of(user, tenant)
    ActsAsTenant.without_tenant { user.tenant_users.find_by!(tenant:).person }
  end

  def subscribe_as(user, signed_stream_name)
    stub_connection current_user: user
    subscribe signed_stream_name:
  end

  def relay(message = MESSAGE) = subscription.send(:relay, message)

  def assert_relayed
    assert_difference -> { transmissions.size }, 1 do
      relay
    end
  end

  def assert_cut_off
    assert_no_difference -> { transmissions.size } do
      relay
    end
    assert_no_streams
  end

  # A test keeps one query cache for its whole run; the cable server gives each
  # message its own executor, and so its own cache.
  def assert_queries_per_message(count)
    assert_queries_count(count) { ActiveRecord::Base.uncached { relay } }
  end

  def assert_refuses(user, *signed_names)
    signed_names.each do |name|
      subscribe_as(user, name)

      assert subscription.rejected?, "expected #{name.inspect} to be refused"
    end
  end

  def foreign_names(channel_name_parts)
    [
      "not-a-signed-name",
      Turbo::StreamsChannel.signed_stream_name(channel_name_parts),
      other_channel.signed_name(*channel_name_parts)
    ]
  end

  def other_channel = self.class.channel_class == Live::NotificationsChannel ? Live::FrameworkActivityChannel : Live::NotificationsChannel
end
