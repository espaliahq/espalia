# frozen_string_literal: true

# Fails a system test that runs past a limit, after printing its name and
# every thread's backtrace, so one stuck test fails with a name instead of
# holding the run until the job's timeout (#827).
class StallWatchdog
  # Far above the slowest system test: CI's whole system job takes about four
  # minutes. SYSTEM_TEST_STALL_SECONDS overrides it.
  LIMIT = Float(ENV.fetch("SYSTEM_TEST_STALL_SECONDS", 600))

  # How long a stalled test gets to unwind before the watchdog ends the process.
  GRACE = 60

  # The process that loads the tests, before Rails forks any parallel worker.
  RUN_PID = Process.pid

  # Raised in the watched thread when its test runs past the limit. Not a
  # StandardError, so a helper's bare `rescue` can't swallow it.
  class Stalled < Exception; end # rubocop:disable Lint/InheritException

  class << self
    # @return [Boolean] whether a test in this process has stalled
    attr_accessor :stalled

    # Ends the run. A parallel worker that just exits leaves the parent
    # waiting on it for good, so a worker first ends the parent's process
    # group: the parent and every other worker.
    #
    # @return [void]
    def end_run
      Process.kill("TERM", -Process.getpgid(RUN_PID)) if Process.pid != RUN_PID && Process.ppid == RUN_PID
    rescue SystemCallError
      nil
    ensure
      Process.exit!(1)
    end
  end

  # Minitest hooks: watch the whole test, setup and teardown included.
  module Hooks
    # Stalled may land only in setup or the test body: Minitest runs teardown
    # outside its error capture, and a raise there can skip the fixture
    # rollback. A stall in teardown is recorded here instead.
    #
    # @return [Minitest::Result]
    def run
      result = Thread.handle_interrupt(Stalled => :never) do
        super
      ensure
        @stall_watchdog&.stop
      end
      record_teardown_stall ? Minitest::Result.from(self) : result
    end

    # @return [void]
    def capture_exceptions(&)
      return super if @stall_watchdog_body_captured

      @stall_watchdog_body_captured = true
      super do
        Thread.handle_interrupt(Stalled => :immediate, &)
      ensure
        @stall_watchdog&.leave_body
      end
    end

    # @return [void]
    def before_setup
      @stall_watchdog = StallWatchdog.new("#{self.class.name}##{name}").start
      super
    end

    private

    def record_teardown_stall
      return false unless @stall_watchdog&.fired? && failures.none? { it.error.is_a?(Stalled) }

      failures << Minitest::UnexpectedError.new(Stalled.new(@stall_watchdog.message).tap { it.set_backtrace(caller) })
      true
    end
  end

  # @param name [String] the test's name, for the report
  # @param limit [Numeric] seconds before the watchdog fires
  # @param grace [Numeric] seconds the test gets to unwind after it fires
  # @param out [IO] where the report goes
  # @param target [Thread] the thread to raise in
  # @param exit [#call] ends the process
  def initialize(name, limit: LIMIT, grace: GRACE, out: $stderr, target: Thread.current, exit: -> { StallWatchdog.end_run })
    @name = name
    @limit = limit
    @grace = grace
    @out = out
    @target = target
    @exit = exit
    @lock = Mutex.new
    @done = Thread::Queue.new
    @in_body = true
  end

  # @return [StallWatchdog] self
  def start
    @watcher = Thread.new do
      next if @done.pop(timeout: @limit)

      next unless fire
      next if @done.pop(timeout: @grace)

      end_process("is still stuck #{@grace}s after it failed")
    end
    self
  end

  # Called as setup and the test body end: from here a stall is recorded,
  # never raised. A raise already on its way is delivered here, where
  # Minitest still captures it.
  #
  # @return [void]
  def leave_body
    Thread.handle_interrupt(Stalled => :never) { @lock.synchronize { @in_body = false } }
    Thread.handle_interrupt(Stalled => :immediate) { Thread.pass } if Thread.pending_interrupt?(Stalled)
  end

  # @return [Boolean] whether the watchdog fired
  def fired?
    @lock.synchronize { @fired }
  end

  # @return [String] the error message for this test's stall
  def message
    "#{@name} ran past #{@limit}s; every thread's backtrace is on stderr"
  end

  # Stops watching. Once it returns, the watchdog raises nothing more.
  #
  # @return [void]
  def stop
    Thread.handle_interrupt(Stalled => :never) do
      @lock.synchronize { @stopped = true }
      @done.push(true)
    end
    @watcher&.join
  end

  # @param why [String, nil] why the process ends, if it does
  # @return [String] the test's name and every thread's backtrace
  def report(why = nil)
    lines = [ "[stall watchdog] #{@name} still running after #{@limit}s. Every thread:" ]
    Thread.list.each do |thread|
      lines << "-- #{thread.inspect}"
      lines.concat(Array(thread.backtrace).map { "     #{it}" })
    end
    lines << "[stall watchdog] #{@name} #{why}; ending the process." if why
    lines.join("\n")
  end

  private

  # @return [Boolean] whether this test stalled first
  def fire
    poisoned = @lock.synchronize do
      next false if @stopped
      next true if StallWatchdog.stalled

      StallWatchdog.stalled = true
      @fired = true
      @out.puts(report)
      @target.raise(Stalled, message) if @in_body
      return true
    end
    end_process("stalled after an earlier test did") if poisoned
    false
  end

  def end_process(why)
    @lock.synchronize do
      next if @stopped

      @out.puts(report(why))
      @out.flush
      @exit.call
    end
  end
end
