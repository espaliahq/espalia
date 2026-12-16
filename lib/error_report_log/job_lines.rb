# frozen_string_literal: true

# Attached to :active_job in place of ActiveJob::LogSubscriber. Each line about a failed job keeps the
# job's class, id, queue, timing and attempts, and names the error through ErrorReportLog.describe. A failed
# perform or step follows it with the cleaned backtrace; the other lines give only the first application frame.
# Every other line is Rails' own.
# test/initializers/error_log_lines_test.rb fails when Rails adds a line that writes an error.
class ErrorReportLog::JobLines < ActiveJob::LogSubscriber
  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def enqueue(event)
    failed_enqueue(event) || super
  end

  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def enqueue_at(event)
    failed_enqueue(event) || super
  end

  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def perform(event)
    job, ex = event.payload.values_at(:job, :exception_object)
    return super unless ex

    error { "Error performing #{job.class.name} (Job ID: #{job.job_id}) from #{queue_name(event)} in #{event.duration.round(2)}ms: #{traced(ex)}" }
  end

  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def enqueue_retry(event)
    job, ex, wait = event.payload.values_at(:job, :error, :wait)
    return super unless ex

    info { "Retrying #{job.class} (Job ID: #{job.job_id}) after #{job.executions} attempts in #{wait.to_i} seconds, due to a #{name(ex)}." }
  end

  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def retry_stopped(event)
    job, ex = event.payload.values_at(:job, :error)
    error { "Stopped retrying #{job.class} (Job ID: #{job.job_id}) due to a #{name(ex)}, which reoccurred on #{job.executions} attempts." }
  end

  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def discard(event)
    job, ex = event.payload.values_at(:job, :error)
    error { "Discarded #{job.class} (Job ID: #{job.job_id}) due to a #{name(ex)}." }
  end

  # @param event [ActiveSupport::Notifications::Event]
  # @return [void]
  def step(event)
    job, step, ex = event.payload.values_at(:job, :step, :exception_object)
    return super if event.payload[:interrupted] || !ex

    error { "Error during step '#{step.name}' at cursor '#{step.cursor}' for #{job.class} (Job ID: #{job.job_id}) in #{event.duration.round(2)}ms: #{traced(ex)}" }
  end

  private

  def failed_enqueue(event)
    job = event.payload[:job]
    ex = event.payload[:exception_object] || job.enqueue_error
    return unless ex

    error { "Failed enqueuing #{job.class.name} to #{queue_name(event)}: #{name(ex)}" }
    true
  end

  def traced(error)
    [ "#{ErrorReportLog.describe(error)}:", *backtrace_cleaner.clean(error.backtrace || []) ].join("\n")
  end

  def name(error)
    frame = backtrace_cleaner.clean(error.backtrace || []).first.to_s[/\A[^:]+:\d+/]
    frame ? "#{ErrorReportLog.describe(error)} at #{frame}" : ErrorReportLog.describe(error)
  end
end
