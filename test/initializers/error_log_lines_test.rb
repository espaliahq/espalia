# frozen_string_literal: true

require "test_helper"

class ErrorLogLinesTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  SECRET = "fixture-person@example.test"
  FILE_LINE_SECRET = "app/example.rb:1: #{SECRET}"
  # The parser's message quotes these lines and names the second.
  UNPARSABLE = "x = %q(#{SECRET}) +\n  def ("
  UNREADABLE = "# \xFF\xFE\nx = 1 +\n  def ("
  WRITES_AN_ERROR = /\.message\b|enqueue_error/
  WATCHED_GEMS = (Gem.loaded_specs.fetch("rails").dependencies.map(&:name) - [ "bundler" ] + [ "solid_queue" ]).freeze
  HOOKS = {
    "action_dispatch/middleware/debug_exceptions.rb" => ErrorReportLog::RequestLines,
    "action_controller/log_subscriber.rb" => ErrorReportLog::ControllerLines,
    "action_mailer/log_subscriber.rb" => ErrorReportLog::MailLines,
    "active_support/log_subscriber.rb" => ErrorReportLog::SubscriberLines,
    "active_job/log_subscriber.rb" => ErrorReportLog::JobLines,
    "solid_queue/log_subscriber.rb" => ErrorReportLog::QueueLines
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

  class SyntaxErrorJob < ApplicationJob
    def perform = raise(SyntaxError, FILE_LINE_SECRET)
  end

  class RefusingAdapter
    def enqueue(_job) = raise(ActiveJob::EnqueueError, SECRET)
    def enqueue_at(_job, _at) = raise(ActiveJob::EnqueueError, SECRET)
  end

  def logged(owner)
    log = StringIO.new
    original = owner.logger
    owner.logger = ActiveSupport::Logger.new(log)
    yield
    log.string
  ensure
    owner.logger = original
  end

  def job_log(&) = logged(ActiveJob::Base, &)
  def queue_log(&) = logged(SolidQueue, &)

  def event(name, payload)
    now = Time.current
    ActiveSupport::Notifications::Event.new(name, now, now, "t", payload)
  end

  def raised(error)
    raise error
  rescue error.class => e
    e
  end

  def controller_line
    logged(ActionController::Base) do
      ActionController::LogSubscriber.new.rescue_from_callback(event("rescue_from_callback.action_controller", exception: raised(KeyError.new(SECRET))))
    end
  end

  def mail_line
    logged(ActionMailer::Base) do
      payload = { message_id: "fixture-id@example.test", exception_object: raised(RuntimeError.new("550 <#{SECRET}>: Recipient address rejected")) }
      ActionMailer::Base.logger.level = :info
      ActionMailer::LogSubscriber.new.deliver(event("deliver.action_mailer", payload))
    end
  end

  def subscriber_line
    logged(ActiveSupport::LogSubscriber) do
      ActiveSupport.error_reporter.stub(:report, nil) { ActiveSupport::LogSubscriber.new.log_exception("fixture.event", raised(KeyError.new(SECRET))) }
    end
  end

  def every_job_line
    job_log do
      [ FailingJob, StoppingJob, SteppingJob ].each { |job| assert_raises(KeyError) { job.perform_now } }
      DiscardingJob.perform_now
      RetryingJob.perform_now
      FailingJob.stub(:queue_adapter, RefusingAdapter.new) { FailingJob.perform_later }
    end
  end

  def syntax_error_lines(as_cause: false, in_template: false, parsed: nil, cleaner: Rails.backtrace_cleaner)
    error = begin
      begin
        parsed ? eval(parsed, binding, "app/example.rb", 1) : raise(SyntaxError, FILE_LINE_SECRET) # rubocop:disable Security/Eval
      rescue SyntaxError
        raise ActionView::Template::Error, fixture_template if in_template
        as_cause ? raise(ArgumentError, "fixture") : raise
      end
    rescue SyntaxError, ArgumentError, ActionView::Template::Error => e
      e
    end
    wrapper = ActionDispatch::ExceptionWrapper.new(cleaner, error)
    ActionDispatch::DebugExceptions.new(->(_env) { }).send(:compose_exception_message, wrapper).join("\n")
  end

  def cleaner_silencing(&silencer) = ActiveSupport::BacktraceCleaner.new.tap { it.add_silencer(&silencer) }

  # Named after the file in FILE_LINE_SECRET, so the source excerpt is cut at the line the message names.
  def fixture_template
    ActionView::Template.new("<p>fixture</p>", "app/example.rb", ActionView::Template::Handlers::ERB, locals: [])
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

  should "override every method of a Rails or Solid Queue log subscriber that writes an error to the log" do
    files = WATCHED_GEMS.flat_map do |gem|
      lib = File.join(Gem.loaded_specs.fetch(gem).full_gem_path, "lib")
      Dir[File.join(lib, "**", "*log_subscriber*.rb")].map { [ gem, lib, it.delete_prefix("#{lib}/") ] }
    end
    files << [ "actionpack", File.join(Gem.loaded_specs.fetch("actionpack").full_gem_path, "lib"), "action_dispatch/middleware/debug_exceptions.rb" ]
    assert_includes files.map(&:last), "solid_queue/log_subscriber.rb"

    files.each do |gem, lib, path|
      writers = []
      walk = ->(node) { (writers << node.name if node.is_a?(Prism::DefNode) && node.slice.match?(WRITES_AN_ERROR)) || node.compact_child_nodes.each(&walk) }
      walk.(Prism.parse_file(File.join(lib, path)).value)
      hook = HOOKS[path]
      overridden = hook ? hook.instance_methods(false) + hook.private_instance_methods(false) : []
      unhooked = writers - overridden

      assert_empty unhooked,
                   "#{gem} #{Gem.loaded_specs.fetch(gem).version} writes an error message in #{unhooked.join(', ')} (#{path}). " \
                   "After a Rails or Solid Queue upgrade, re-read that file and override each such method in " \
                   "#{hook || 'a hook listed in HOOKS'} so it names the error through ErrorReportLog.describe"
    end
  end

  should "hook the overrides into the running app, with JobLines the only Active Job log subscriber" do
    assert_equal ErrorReportLog::RequestLines, ActionDispatch::DebugExceptions.ancestors.first
    assert_equal ErrorReportLog::ControllerLines, ActionController::LogSubscriber.ancestors.first
    assert_equal ErrorReportLog::MailLines, ActionMailer::LogSubscriber.ancestors.first
    assert_equal ErrorReportLog::SubscriberLines, ActiveSupport::LogSubscriber.ancestors.first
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

  should "name an unhandled SyntaxError as itself, not the proxy Rails wraps it in, with the switch off and on" do
    log = with_log_error_messages(false) { syntax_error_lines }

    assert_includes log, "SyntaxError:"
    assert_not_includes log, "Proxy"
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { syntax_error_lines }, "SyntaxError: #{FILE_LINE_SECRET}"
  end

  should "keep a SyntaxError's message out of the trace and source excerpt, as the error or a cause, while the switch is off" do
    [ false, true ].each do |as_cause|
      log = with_log_error_messages(false) { syntax_error_lines(as_cause:) }

      assert_match %r{^test/initializers/error_log_lines_test\.rb:\d+:in }, log
      assert_not_includes log, SECRET
      assert_includes with_log_error_messages(true) { syntax_error_lines(as_cause:) }, "\n#{FILE_LINE_SECRET}"
    end
  end

  should "keep a SyntaxError's message out of a template error's log while the switch is off" do
    log = with_log_error_messages(false) { syntax_error_lines(in_template: true) }

    assert_includes log, "ActionView::Template::Error\nCaused by: "
    assert_includes log, "1: <p>fixture</p>"
    assert_match %r{^test/initializers/error_log_lines_test\.rb:\d+:in }, log
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { syntax_error_lines(in_template: true) }, "\n#{FILE_LINE_SECRET}"
  end

  should "name a SyntaxError behind a template error as SyntaxError, with the switch off and on" do
    assert_includes with_log_error_messages(false) { syntax_error_lines(in_template: true) }, "\nCaused by: SyntaxError\n"
    assert_includes with_log_error_messages(true) { syntax_error_lines(in_template: true) }, "\nCaused by: SyntaxError: "
  end

  should "lead a parsed SyntaxError's trace with the file and line the parser named, and no other message text, while the switch is off" do
    [ {}, { as_cause: true }, { in_template: true } ].each do |placement|
      log = with_log_error_messages(false) { syntax_error_lines(parsed: UNPARSABLE, **placement) }

      assert_match %r{^app/example\.rb:2$}, log, placement
      assert_match %r{^test/initializers/error_log_lines_test\.rb:\d+:in }, log, placement
      assert_not_includes log, SECRET, placement
      assert_not_includes log, "syntax error", placement
    end
  end

  should "keep a parsed SyntaxError's location when the backtrace cleaner silences its path" do
    cleaner = cleaner_silencing { it.start_with?("app/example.rb") }
    log = with_log_error_messages(false) { syntax_error_lines(parsed: UNPARSABLE, cleaner:) }

    assert_match %r{^app/example\.rb:2$}, log
    assert_match %r{error_log_lines_test\.rb:\d+:in }, log
  end

  should "fall back to a parsed SyntaxError's noisy frames when the cleaner keeps only its location" do
    cleaner = cleaner_silencing { !it.start_with?("app/example.rb") }
    log = with_log_error_messages(false) { syntax_error_lines(parsed: UNPARSABLE, cleaner:) }

    assert_match %r{^app/example\.rb:2$}, log
    assert_match %r{error_log_lines_test\.rb:\d+:in }, log
  end

  # Rails' own wrapper cannot yet read such a message, so this asks for the location directly.
  should "find a parsed SyntaxError's location when the source it quotes is not valid UTF-8" do
    error = begin
      eval(UNREADABLE, binding, "app/example.rb", 1) # rubocop:disable Security/Eval
    rescue SyntaxError => e
      e
    end

    assert_not error.message.valid_encoding?
    assert_equal "app/example.rb:3", ActionDispatch::DebugExceptions.new(->(_env) { }).send(:syntax_error_location, error)
  end

  should "find a parsed SyntaxError's location as UTF-8 when its path is in another encoding" do
    path = "app/caf\u00e9.rb".encode(Encoding::ISO_8859_1)
    error = begin
      eval("x = 1 +\n  def (", binding, path, 1) # rubocop:disable Security/Eval
    rescue SyntaxError => e
      e
    end

    location = ActionDispatch::DebugExceptions.new(->(_env) { }).send(:syntax_error_location, error)

    assert_equal Encoding::UTF_8, location.encoding
    assert location.valid_encoding?
    assert_match(/\Aapp\/caf.+\.rb(:2)?\z/, location)
  end

  should "keep a SyntaxError's message out of a failed job's trace while the switch is off" do
    failing = -> { job_log { assert_raises(SyntaxError) { SyntaxErrorJob.perform_now } } }
    log = with_log_error_messages(false, &failing)

    assert_match(/Error performing .*SyntaxErrorJob .*: SyntaxError:\n/, log)
    assert_match %r{^test/initializers/error_log_lines_test\.rb:\d+:in }, log
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true, &failing), "SyntaxError: #{FILE_LINE_SECRET}"
  end

  should "name Solid Queue's errors by class only, and leave out a recurring task's enqueue error, while the switch is off" do
    log = with_log_error_messages(false) { queue_lines }

    assert_match(/Error in thread .*error: "KeyError"/, log)
    assert_match(/Error enqueuing recurring task .*task: "nightly"/, log)
    assert_no_match(/enqueue_error/, log)
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { queue_lines }, SECRET
  end

  should "name an error a controller rescues by class and frame only while the switch is off" do
    log = with_log_error_messages(false) { controller_line }

    assert_match %r{\Arescue_from handled KeyError - test/initializers/error_log_lines_test\.rb:\d+:in }, log
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { controller_line }, "rescue_from handled KeyError: #{SECRET} - "
  end

  should "keep a failed delivery's message id and error class, and no recipient address, while the switch is off" do
    log = with_log_error_messages(false) { mail_line }

    assert_equal "Failed delivery of mail fixture-id@example.test error_class=RuntimeError\n", log
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { mail_line }, "error_class=RuntimeError error_message=\"550 <#{SECRET}>"
  end

  should "name an error a log subscriber raises by class only while the switch is off" do
    log = with_log_error_messages(false) { subscriber_line }

    assert_equal "Could not log \"fixture.event\" event. KeyError\n", log
    assert_not_includes log, SECRET
    assert_includes with_log_error_messages(true) { subscriber_line }, "KeyError: #{SECRET}"
  end
end
