# frozen_string_literal: true

require "test_helper"

class ApplicationCable::ConnectionTest < ActionCable::Connection::TestCase
  setup do
    @tenant = create(:tenant)
    @account = create(:user)
    @membership = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @account) }
  end

  should "reject a connection with no signed-in account" do
    assert_reject_connection { connect env: { "warden" => signed_in(nil) } }
    assert_reject_connection { connect }
  end

  should "accept a member" do
    connect env: { "warden" => signed_in(@account) }

    assert_equal @account, connection.current_user
  end

  should "reject an account with no membership left, even holding a stream name signed for it" do
    stream = Turbo::StreamsChannel.signed_stream_name([ @account, :notifications ])
    ActsAsTenant.without_tenant { @membership.destroy! }

    assert_reject_connection { connect params: { signed_stream_name: stream }, env: { "warden" => signed_in(@account) } }
  end

  private

  def signed_in(user)
    Struct.new(:account) { def user(_scope) = account }.new(user)
  end
end
