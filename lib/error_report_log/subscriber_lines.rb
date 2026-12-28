# frozen_string_literal: true

# Prepended on ActiveSupport::LogSubscriber so the line written when a log subscriber itself
# raises names the error through ErrorReportLog.describe, with no backtrace: Rails still reports the error,
# and ErrorReportLog writes that report.
# test/initializers/error_log_lines_test.rb fails when Rails changes it.
module ErrorReportLog::SubscriberLines
  # @param name [String] the event the subscriber failed to log
  # @param e [Exception]
  # @return [void]
  def log_exception(name, e)
    ActiveSupport.error_reporter.report(e, source: name)
    logger&.error "Could not log \"#{name}\" event. #{ErrorReportLog.describe(e)}"
  end
end
