# frozen_string_literal: true

# Runs a block with config.x.log_error_messages set, so a test can show what a log line carries either way.
module LogErrorMessages
  # @param on [Boolean]
  # @yield with the switch set
  # @return [Object] the block's value
  def with_log_error_messages(on)
    original = Rails.configuration.x.log_error_messages
    Rails.configuration.x.log_error_messages = on
    yield
  ensure
    Rails.configuration.x.log_error_messages = original
  end
end
