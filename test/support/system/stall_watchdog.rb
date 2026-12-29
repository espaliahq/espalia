# frozen_string_literal: true

# Ends the run when a system test runs past a limit, after printing the
# test's name and every thread's backtrace, so a stuck test stops the run
# with a name instead of holding it until the job's timeout (#827).
#
# It never raises into the stuck test: a raise there can land in teardown,
# skip the fixture rollback or leave the browser's connection mid-response.
class StallWatchdog
  # Above the worst a failing test can take on the suite's own timeouts (three
  # 120s browser retries in setup, then a screenshot and a reset in teardown),
  # so only a test that will not end reaches it. SYSTEM_TEST_STALL_SECONDS
  # overrides it; 0 or less turns the watchdog off, e.g. to sit at a breakpoint.
  LIMIT = Float(ENV.fetch("SYSTEM_TEST_STALL_SECONDS", 1200))

  # Stops counting while the machine sleeps; macOS's CLOCK_MONOTONIC does not.
  AWAKE_CLOCK = defined?(Process::CLOCK_UPTIME_RAW) ? Process::CLOCK_UPTIME_RAW : Process::CLOCK_MONOTONIC

  # How long the report may take to write before the run ends without it, so a
  # stderr nobody reads can't hold the stall it reports.
  WRITE_SECONDS = 5

  # The process that loads the tests, before Rails forks any parallel worker.
  RUN_PID = Process.pid

  # Ends the run with a failing exit. A parallel worker that just exits leaves
  # the parent waiting on it for good, so a worker ends the parent first, and
  # the other workers before it: they would run on, holding the test database
  # and their browsers, until each asked the gone parent for its next test.
  #
  # @return [void]
  def self.end_run
    if Process.pid != RUN_PID && Process.ppid == RUN_PID
      [ *other_workers, RUN_PID ].each { |pid| terminate(pid) }
    end
  ensure
    Process.exit!(1)
  end

  # @return [Array<Integer>] the run's other processes, which are its workers
  def self.other_workers
    IO.popen([ "pgrep", "-P", RUN_PID.to_s ], &:read).split.map(&:to_i) - [ Process.pid ]
  rescue SystemCallError
    []
  end

  # @param pid [Integer]
  # @return [void]
  def self.terminate(pid)
    Process.kill("TERM", pid)
  rescue SystemCallError
    nil
  end

  # Minitest hooks: watch the whole test, setup and teardown included.
  module Hooks
    # @return [Minitest::Result]
    def run
      super
    ensure
      @stall_watchdog&.stop
    end

    # @return [void]
    def before_setup
      @stall_watchdog = StallWatchdog.new("#{self.class.name}##{name}")
      @stall_watchdog.start
      super
    end
  end

  # @param name [String] the test's name, for the report
  # @param limit [Numeric] seconds before the watchdog ends the run
  # @param out [IO] where the report goes
  # @param write_seconds [Numeric] the most the report may take to write
  # @param exit [#call] ends the run
  def initialize(name, limit: LIMIT, out: $stderr, write_seconds: WRITE_SECONDS, exit: -> { StallWatchdog.end_run })
    @name = name
    @limit = limit
    @out = out
    @write_seconds = write_seconds
    @exit = exit
    @lock = Mutex.new
    @done = Thread::Queue.new
  end

  # @return [StallWatchdog] self
  def start
    @watcher = Thread.new { end_run if stalled? } if @limit.positive?
    self
  end

  # Stops watching. Once it returns, the watchdog ends nothing.
  #
  # @return [void]
  def stop
    @lock.synchronize { @stopped = true }
    @done.push(true)
    @watcher&.join
  end

  # @return [String] the test's name and every thread's backtrace
  def report
    lines = [ "[stall watchdog] #{@name} still running after #{@limit}s; ending the run. Every thread:" ]
    Thread.list.each do |thread|
      lines << "-- #{thread.inspect}"
      lines.concat(Array(thread.backtrace).map { "     #{it}" })
    end
    lines.join("\n")
  end

  private

  def stalled?
    deadline = awake_seconds + @limit
    loop do
      remaining = deadline - awake_seconds
      return true if remaining <= 0
      return false if @done.pop(timeout: remaining)
    end
  end

  def awake_seconds = Process.clock_gettime(AWAKE_CLOCK)

  def end_run
    @lock.synchronize { @ending = !@stopped }
    return unless @ending

    begin
      Thread.new do
        @out.puts(report)
        @out.flush
      rescue StandardError
        nil
      end.join(@write_seconds)
    ensure
      @exit.call
    end
  end
end
