# frozen_string_literal: true

# Puma::LogWriter#ssl_error without the peer certificate's subject, which the client chose.
module ErrorReportLog::PumaLines::LogWriter
  # @param error [Exception]
  # @param ssl_socket [Puma::MiniSSL::Socket]
  # @return [void]
  def ssl_error(error, ssl_socket)
    peeraddr = ssl_socket.peeraddr.last rescue "<unknown>"
    @error_logger.info(error: error, text: "SSL error, peer: #{peeraddr}")
  end
end
