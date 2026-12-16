# frozen_string_literal: true

Rails.application.config.after_initialize do
  Rails.error.subscribe(ErrorReportLog.new)

  ActionDispatch::DebugExceptions.prepend(ErrorReportLog::RequestLines)
  SolidQueue::LogSubscriber.prepend(ErrorReportLog::QueueLines)
  ActiveJob::LogSubscriber.detach_from(:active_job)
  ErrorReportLog::JobLines.attach_to(:active_job, inherit_all: true)

  Rails.logger.info("[error_report] error messages in log lines: #{Rails.configuration.x.log_error_messages ? 'on' : 'off'} (LOG_ERROR_MESSAGES)")
end
