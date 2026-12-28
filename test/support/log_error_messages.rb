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

  # @yield with the switch on and Rails.logger writing to a buffer
  # @return [Array<String>] the [error_report] lines the block logged
  def error_report_lines
    original = Rails.logger
    log = StringIO.new
    Rails.logger = ActiveSupport::Logger.new(log)
    with_log_error_messages(true) { yield }
    log.string.lines.grep(/\[error_report\]/)
  ensure
    Rails.logger = original
  end
end
