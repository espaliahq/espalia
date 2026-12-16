# frozen_string_literal: true

require "test_helper"

class ErrorLogLinesTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  SECRET = "fixture-person@example.test"
  WRITES_AN_ERROR = /\.message\b|enqueue_error/
  HOOKS = {
    "actionpack" => [ "action_dispatch/middleware/debug_exceptions.rb", ErrorReportLog::RequestLines ],
    "activejob" => [ "active_job/log_subscriber.rb", ErrorReportLog::JobLines ],
    "solid_queue" => [ "solid_queue/log_subscriber.rb", ErrorReportLog::QueueLines ]
  }.freeze

  class FailingJob < ApplicationJob
    def perform = raise(KeyError, SECRET)
  end

  class DiscardingJob < ApplicationJob
    discard_on KeyError
    def perform = raise(KeyError, SECRET)
  end

  class RetryingJob < ApplicationJob
    retry_on KeyError, attempts: 2
    def perform = raise(KeyError, SECRET)
  end

  class StoppingJob < ApplicationJob
    retry_on KeyError, attempts: 1
    def perform = raise(KeyError, SECRET)
  end

  class SteppingJob < ApplicationJob
    include ActiveJob::Continuable
    def perform = step(:first) { raise KeyError, SECRET }
  end

  class RefusingAdapter
    def enqueue(_job) = raise(ActiveJob::EnqueueError, SECRET)
    def enqueue_at(_job, _at) = raise(ActiveJob::EnqueueError, SECRET)
  end

  def job_log
    log = StringIO.new
    original = ActiveJob::Base.logger
    ActiveJob::Base.logger = ActiveSupport::Logger.new(log)
    yield
    log.string
  ensure
    ActiveJob::Base.logger = original
  end

  def queue_log(&)
    log = StringIO.new
    original = SolidQueue.logger
    SolidQueue.logger = ActiveSupport::Logger.new(log)
    yield
    log.string
  ensure
    SolidQueue.logger = original
  end

  def every_job_line
    job_log do
      [ FailingJob, StoppingJob, SteppingJob ].each { |job| assert_raises(KeyError) { job.perform_now } }
      DiscardingJob.perform_now
      RetryingJob.perform_now
      FailingJob.stub(:queue_adapter, RefusingAdapter.new) { FailingJob.perform_later }
    end
  end

  def request_lines
    error = begin
      begin
        raise KeyError, SECRET
      rescue KeyError
        raise ArgumentError, SECRET
      end
    rescue ArgumentError => e
      e
    end
    wrapper = ActionDispatch::ExceptionWrapper.new(Rails.backtrace_cleaner, error)
    ActionDispatch::DebugExceptions.new(->(_env) { }).send(:compose_exception_message, wrapper).join("\n")
  end

  def queue_lines
    error = KeyError.new(SECRET)
    now = Time.current
    queue_log do
      subscriber = SolidQueue::LogSubscriber.new
      subscriber.thread_error(ActiveSupport::Notifications::Event.new("thread_error.solid_queue", now, now, "t", { error: }))
      payload = { task: "nightly", at: now, active_job_id: nil, enqueue_error: "KeyError: #{SECRET}" }
      subscriber.enqueue_recurring_task(ActiveSupport::Notifications::Event.new("enqueue_recurring_task.solid_queue", now, now, "t", payload))
    end
  end

  should "override every Rails and Solid Queue method that writes an error to the log" do
    HOOKS.each do |gem, (path, hook)|
      file = File.join(Gem.loaded_specs.fetch(gem).full_gem_path, "lib", path)
      writers = []
      walk = ->(node) { (writers << node.name if node.is_a?(Prism::DefNode) && node.slice.match?(WRITES_AN_ERROR)) || node.compact_child_nodes.each(&walk) }
      walk.(Prism.parse_file(file).value)
      overridden = hook.instance_methods(false) + hook.private_instance_methods(false)
      unhooked = writers - overridden

      assert_empty unhooked,
                   "#{gem} #{Gem.loaded_specs.fetch(gem).version} writes an error message in #{unhooked.join(', ')} (#{path}). " \
                   "After a Rails or Solid Queue upgrade, re-read that file and override each such method in #{hook} " \
                   "so it names the error through ErrorReportLog.describe"
    end
  end

  should "hook the overrides into the running app, with JobLines the only Active Job log subscriber" do
    assert_equal ErrorReportLog::RequestLines, ActionDispatch::DebugExceptions.ancestors.first
    assert_equal ErrorReportLog::QueueLines, SolidQueue::LogSubscriber.ancestors.first
    assert_equal [ ErrorReportLog::JobLines ], ActiveSupport::Subscriber.subscribers.map(&:class).select { it <= ActiveJob::LogSubscriber }
    assert ActiveSupport::Subscriber.subscribers.find { it.is_a?(ErrorReportLog::JobLines) }.patterns.key?("perform_start.active_job")
  end

  should "name each failed job's error by class, never its message, while the switch is off" do
    log = with_log_error_messages(false) { every_job_line }

    [ /Error performing .*FailingJob .*: KeyError:$/,
      /Discarded .*DiscardingJob .* due to a KeyError at test\/initializers\/error_log_lines_test\.rb:\d+\.$/,
      /Retrying .*RetryingJob .* due to a KeyError at test\/initializers\/error_log_lines_test\.rb:\d+\.$/,
      /Stopped retrying .*StoppingJob .* due to a KeyError at \S+, which reoccurred on 1 attempts\.$/,
      /Error during step 'first' .*SteppingJob .*: KeyError:$/,
      /Failed enqueuing .*FailingJob to \S+: ActiveJob::EnqueueError at \S+$/ ].each { assert_match it, log }
    assert_not_includes log, SECRET
  end

  should "follow a failed perform or step with its cleaned backtrace, no line of it holding the message, while the switch is off" do
    log = with_log_error_messages(false) { every_job_line }

    [ "Error performing", "Error during step" ].each do |head|
      entry = log[/^#{head}[^\n]*\n(?:\S[^\n]*:\d+:in [^\n]*\n)+/]
      assert entry, "#{head} has no backtrace"
      assert_match %r{^test/initializers/error_log_lines_test\.rb:\d+:in }, entry
      assert entry.lines.none? { it.include?(SECRET) }, entry
    end
  end

  should "add the message after the class while the switch is on" do
    log = with_log_error_messages(true) { every_job_line }

    assert_match(/Discarded .*DiscardingJob .* due to a KeyError: #{SECRET} at \S+\.$/, log)
  end

  should "name an unhandled request error and its cause by class only, keeping the trace, while the switch is off" do
    log = with_log_error_messages(false) { request_lines }

    assert_includes log, "ArgumentError:"
    assert_includes log, "Caused by: KeyError"
    assert_includes log, "test/initializers/error_log_lines_test.rb"
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { request_lines }, "ArgumentError: #{SECRET}"
  end

  should "name Solid Queue's errors by class only, and leave out a recurring task's enqueue error, while the switch is off" do
    log = with_log_error_messages(false) { queue_lines }

    assert_match(/Error in thread .*error: "KeyError"/, log)
    assert_match(/Error enqueuing recurring task .*task: "nightly"/, log)
    assert_no_match(/enqueue_error/, log)
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { queue_lines }, SECRET
  end
end
