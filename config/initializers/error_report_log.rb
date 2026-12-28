# frozen_string_literal: true

Rails.application.config.after_initialize do
  Rails.error.subscribe(ErrorReportLog.new)

  ActionDispatch::DebugExceptions.prepend(ErrorReportLog::RequestLines)
  ActiveSupport::LogSubscriber.prepend(ErrorReportLog::SubscriberLines)
  ActionController::LogSubscriber.prepend(ErrorReportLog::ControllerLines)
  require "action_mailer/log_subscriber"
  ActionMailer::LogSubscriber.prepend(ErrorReportLog::MailLines)
  SolidQueue::LogSubscriber.prepend(ErrorReportLog::QueueLines)
  ActiveJob::LogSubscriber.detach_from(:active_job)
  ErrorReportLog::JobLines.attach_to(:active_job, inherit_all: true)
  ActionCable::Connection::Subscriptions.prepend(ErrorReportLog::CableLines::Subscriptions)
  ActionCable::Connection::Base.prepend(ErrorReportLog::CableLines::Connection)
  ActionCable::Channel::Base.prepend(ErrorReportLog::CableLines::Channel)
  ActionCable::Server::Worker.prepend(ErrorReportLog::CableLines::Worker)
  require "puma/log_writer"
  Puma::ErrorLogger.prepend(ErrorReportLog::PumaLines::ErrorLogger)
  Puma::LogWriter.prepend(ErrorReportLog::PumaLines::LogWriter)

  Rails.logger.info("[error_report] error messages in log lines: #{Rails.configuration.x.log_error_messages ? 'on' : 'off'} (LOG_ERROR_MESSAGES)")
end
