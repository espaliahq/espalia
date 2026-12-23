# frozen_string_literal: true

# Prepended on ActionCable::Connection::Base, which includes InternalChannel. Most of these lines run
# before sign-in: the Origin and upgrade lines keep no header value, and a socket error's message is capped.
module ErrorReportLog::CableLines::Connection
  # @param websocket_message [String]
  # @return [void]
  def dispatch_websocket_message(websocket_message)
    if websocket.alive?
      handle_channel_command decode(websocket_message)
    else
      logger.error "Ignoring message processed after the WebSocket was closed"
    end
  end

  # @param message [String] websocket-driver's error message, which can quote a request header
  # @return [void]
  def on_error(message)
    text = ErrorReportLog.text_of(message)
    logger.error "WebSocket error occurred#{": #{ErrorReportLog.capped(text)}" if text}"
  end

  private

  def allow_request_origin?
    return true if server.config.disable_request_forgery_protection

    proto = Rack::Request.new(env).ssl? ? "https" : "http"
    if server.config.allow_same_origin_as_host && env["HTTP_ORIGIN"] == "#{proto}://#{env['HTTP_HOST']}"
      true
    elsif Array(server.config.allowed_request_origins).any? { |allowed_origin| allowed_origin === env["HTTP_ORIGIN"] }
      true
    else
      logger.error("Request origin not allowed")
      false
    end
  end

  def invalid_request_message = "Failed to upgrade to WebSocket"

  def successful_request_message = "Successfully upgraded to WebSocket"

  def process_internal_message(message)
    case message["type"]
    when "disconnect"
      logger.info "Removing connection (#{connection_identifier})"
      close(reason: ActionCable::INTERNAL[:disconnect_reasons][:remote], reconnect: message.fetch("reconnect", true))
    end
  rescue Exception => e
    logger.error "There was an exception - #{ErrorReportLog.describe(e)}"
    logger.error ErrorReportLog::CableLines.frames(e)

    close
  end
end
