# frozen_string_literal: true

# Fails a test whose block enqueues a job or sends a broadcast. Cable runs on
# the async adapter in test, which assert_no_broadcasts cannot read, and every
# Live and Turbo stream reaches ActionCable.server.broadcast.
module NoSideEffects
  include ActiveJob::TestHelper

  # @yield the code that must stay inside the database
  # @return [Object] the block's value
  def assert_no_side_effects
    broadcasts = []
    result = nil
    ActionCable.server.stub(:broadcast, ->(name, *, **) { broadcasts << name }) do
      assert_no_enqueued_jobs { result = yield }
    end
    assert_empty broadcasts, "expected no broadcasts"
    result
  end
end
