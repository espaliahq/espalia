# frozen_string_literal: true

# Puma::ErrorLogger without the request: its title names the error through ErrorReportLog::PumaLines, and
# its debug line keeps the backtrace but not the request's headers and body.
module ErrorReportLog::PumaLines::ErrorLogger
  # @param options [Hash] Puma's :error, :req and :text
  # @return [String]
  def title(options = {})
    text = options[:text]
    error = options[:error]

    string_block = [ Time.now.to_s ]
    string_block << " #{text}" if text
    string_block << ": #{ErrorReportLog::PumaLines.describe(error)}" if error
    hex = ->(str) { str.bytes.map { |byte| "\\x%02X" % byte }.join }
    string_block.join.dup.force_encoding(Encoding::UTF_8).scrub(&hex).gsub(/[\p{Cc}\u2028\u2029]/, &hex)
  end

  # @param options [Hash] Puma's :error, :req and :text
  # @return [void]
  def debug(options = {})
    return unless @debug

    error = options[:error]
    string_block = [ title(options) ]
    string_block.concat(error.backtrace || []) if error
    internal_write string_block.join("\n")
  end
end
