# frozen_string_literal: true

# Action Cable's error lines, rewritten so none quotes what a client sent: a command, its identifier or
# data, a channel name the server never resolved, an Origin header or a raw message. Each override
# copies Rails' method and changes only the log text, since the logger call sits inside the method.
# test/initializers/cable_log_lines_test.rb fails when Rails changes one.
module ErrorReportLog::CableLines
  COMMANDS = %w[subscribe unsubscribe message].freeze

  # @param connection [ActionCable::Connection::Base]
  # @return [String] " from" and the signed-in account's global id, or an empty string before sign-in
  def self.from(connection)
    identifier = connection.connection_identifier
    identifier.present? ? " from #{identifier}" : ""
  end

  # The frames Rails writes after an error's line: file paths, line numbers and method names.
  #
  # @param error [Exception]
  # @param count [Integer, nil] how many frames, or nil for all
  # @param separator [String]
  # @return [String]
  def self.frames(error, count: nil, separator: "\n")
    trace = error.backtrace || []
    (count ? trace.first(count) : trace).join(separator)
  end
end
