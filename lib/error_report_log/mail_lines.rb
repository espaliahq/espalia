# frozen_string_literal: true

# Prepended on ActionMailer::LogSubscriber so a failed delivery's line writes the error's message
# only while config.x.log_error_messages is on. Every other line is Rails' own.
# test/initializers/error_log_lines_test.rb fails when Rails changes it.
module ErrorReportLog::MailLines
  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def deliver(event)
    exception = event.payload[:exception_object]
    return super unless exception

    message = ErrorReportLog.message_of(exception)
    info do
      "Failed delivery of mail #{event.payload[:message_id]} error_class=#{exception.class}" +
        (message ? " error_message=#{message.inspect}" : "")
    end
    debug { event.payload[:mail] }
  end
end
