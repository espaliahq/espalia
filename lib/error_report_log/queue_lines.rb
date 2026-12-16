# frozen_string_literal: true

# Prepended on SolidQueue::LogSubscriber so its error lines name an error through ErrorReportLog.describe,
# and a recurring task's enqueue error is written only while config.x.log_error_messages is on.
# Overrides a private Solid Queue method; test/initializers/error_log_lines_test.rb fails when it changes.
module ErrorReportLog::QueueLines
  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def enqueue_recurring_task(event)
    text = event.payload[:enqueue_error]
    return super unless text

    message = ErrorReportLog.message_of(SolidQueue::Job::EnqueueError.new(text))
    payload = message ? event.payload.merge(enqueue_error: message) : event.payload.except(:enqueue_error)
    super(ActiveSupport::Notifications::Event.new(event.name, event.time, event.end, event.transaction_id, payload))
  end

  private

  def formatted_error(error)
    ErrorReportLog.describe(error)
  end
end
