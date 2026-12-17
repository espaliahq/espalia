# frozen_string_literal: true

# Rake prints the error that stops a task as ErrorReportLog prints any other: its class, its message only while
# config.x.log_error_messages is on, and the backtrace Rails' cleaner keeps, or the frame that raised it when the
# cleaner keeps none. Rake still exits non-zero.
# Lives under lib/tasks, which Zeitwerk ignores, because the Rakefile loads it before Rails has initialised.
module RakeErrorLines
  # @param ex [Exception]
  # @return [void]
  def display_exception_message_details(ex)
    trace described(ex)
  end

  # @param ex [Exception]
  # @return [void]
  def display_exception_backtrace(ex)
    return super if options.backtrace

    backtrace = Array(ex.backtrace)
    frames = Rails.backtrace_cleaner.clean(backtrace).presence || backtrace.first(1)
    trace frames.join("\n") if frames.any?
  end

  private

  # A task without :environment never sets up the autoloader, so ErrorReportLog is loaded by hand; rake exits next.
  def described(ex)
    require_relative "../error_report_log" unless defined?(ErrorReportLog)
    ErrorReportLog.describe(ex)
  end
end
