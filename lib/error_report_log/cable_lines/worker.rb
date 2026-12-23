# frozen_string_literal: true

# Prepended on ActionCable::Server::Worker. It runs a connection's work, including the sign-in check,
# so the error's name is capped.
module ErrorReportLog::CableLines::Worker
  # @param receiver [Object]
  # @param method [Symbol]
  # @param connection [ActionCable::Connection::Base]
  # @return [void]
  def invoke(receiver, method, *args, connection:, &block)
    work(connection) do
      receiver.send method, *args, &block
    rescue Exception => e
      logger.error "There was an exception - #{ErrorReportLog.capped(ErrorReportLog.describe(e))}"
      logger.error ErrorReportLog::CableLines.frames(e)

      receiver.handle_exception if receiver.respond_to?(:handle_exception)
    end
  end
end
