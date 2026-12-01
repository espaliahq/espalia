# frozen_string_literal: true

require "test_helper"

class ApplicationCable::DisconnectTest < ActiveSupport::TestCase
  include ActionCable::TestHelper

  should "close the later accounts' connections when one account's disconnect fails" do
    failing, closing = create(:user), create(:user)
    connections = ActionCable.server.remote_connections
    flaky = Object.new.tap do |remote|
      remote.define_singleton_method(:where) do |current_user:|
        raise IOError if current_user.id == failing.id

        connections.where(current_user:)
      end
    end

    Rails.logger.stub(:warn, ->(_) { }) do
      assert_broadcasts("action_cable/#{closing.to_gid_param}", 1) do
        ActionCable.server.stub(:remote_connections, flaky) do
          ApplicationCable::Connection.disconnect([ failing.id, closing.id ])
        end
      end
    end
  end
end
