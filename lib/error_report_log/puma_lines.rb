# frozen_string_literal: true

# Puma's error lines, rewritten so none quotes what a client sent: a request line, a header, a query
# string or a forwarded address. Each override copies Puma's method and changes only the log text.
# test/initializers/puma_log_lines_test.rb fails when Puma changes one.
module ErrorReportLog::PumaLines
  # Puma's own text at the start of a malformed request's message, before the part it quotes. Each pattern
  # names its fault in our words, so no text from the message itself reaches the line.
  FAULTS = {
    /\AInvalid HTTP format, parsing fails\. Bad method\b/ => "Invalid HTTP format, parsing fails. Bad method",
    /\AInvalid HTTP format, parsing fails\. Bad path\b/ => "Invalid HTTP format, parsing fails. Bad path",
    /\AInvalid HTTP format, parsing fails\. Bad query\b/ => "Invalid HTTP format, parsing fails. Bad query",
    /\AInvalid HTTP format, parsing fails\. Bad protocol\b/ => "Invalid HTTP format, parsing fails. Bad protocol",
    /\AInvalid HTTP format, parsing fails\. Bad headers\b/ => "Invalid HTTP format, parsing fails. Bad headers",
    /\AInvalid HTTP format, parsing fails\. Are you trying/ => "Invalid HTTP format, parsing fails",
    /\AInvalid Transfer-Encoding\b/ => "Invalid Transfer-Encoding",
    /\AInvalid Content-Length\b/ => "Invalid Content-Length",
    /\AInvalid chunk size\b/ => "Invalid chunk size",
    /\AChunk size cannot be empty or nil\z/ => "Chunk size cannot be empty or nil",
    /\AChunk size mismatch\z/ => "Chunk size mismatch",
    /\AMaximum chunk excess detected\z/ => "Maximum chunk excess detected",
    /\Amaximum size of chunk header exceeded\z/ => "maximum size of chunk header exceeded",
    /\Amaximum size of chunk trailer exceeded\z/ => "maximum size of chunk trailer exceeded",
    /\AHTTP element [A-Z_]+ is longer than the \d+ allowed length/ => "HTTP element is longer than the allowed length",
    /\ARequested start is after data buffer end\.\z/ => "Requested start is after data buffer end",
    /\APayload Too Large\z/ => "Payload Too Large",
    /\AMissing Host header\z/ => "Missing Host header",
    /\AInvalid Host header\z/ => "Invalid Host header",
    /\AUnderscores are not allowed in HTTP framing headers\z/ => "Underscores are not allowed in HTTP framing headers",
    /\A\S+ method is not supported\z/ => "method is not supported"
  }.freeze
  MALFORMED_REQUEST = %w[Puma::HttpParserError Puma::HttpParserError501].freeze

  # A malformed request's error is named by its class and the fault, whatever config.x.log_error_messages
  # says, because its message quotes the request. Any other error follows the switch.
  #
  # @param error [Exception]
  # @return [String]
  def self.describe(error)
    return ErrorReportLog.capped(ErrorReportLog.describe(error)) unless malformed_request?(error)

    fault = fault_of(error)
    fault ? "#{error.class.name}: #{fault}" : error.class.name.to_s
  end

  # @param error [Exception]
  # @return [Boolean]
  def self.malformed_request?(error) = MALFORMED_REQUEST.include?(error.class.name)

  # @param error [Exception]
  # @return [String, nil] the fault Puma's message opens with, or nil when it opens with none we know
  def self.fault_of(error)
    message = error.message.to_s
    FAULTS.find { |pattern, _| pattern.match?(message) }&.last
  rescue StandardError
    nil
  end
end
