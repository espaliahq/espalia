# frozen_string_literal: true

# Prepended on ActionController::LogSubscriber so the line for an error a controller's rescue_from
# handles names it through ErrorReportLog.describe, with the first frame Rails already writes.
# test/initializers/error_log_lines_test.rb fails when Rails changes it.
module ErrorReportLog::ControllerLines
  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def rescue_from_callback(event)
    exception = event.payload[:exception]
    frame = exception.backtrace&.first
    frame = frame&.delete_prefix("#{Rails.root}/") if Rails.root

    info { "rescue_from handled #{ErrorReportLog.describe(exception)} - #{frame}" }
  end
end
