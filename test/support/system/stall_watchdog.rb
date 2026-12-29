# frozen_string_literal: true

# Fails a system test that runs past a limit, after printing its name and
# every thread's backtrace, so one stuck test fails with a name instead of
# holding the run until the job's timeout (#827).
class StallWatchdog
  # Far above the slowest system test: CI's whole system job takes about four
  # minutes. SYSTEM_TEST_STALL_SECONDS overrides it.
  LIMIT = Float(ENV.fetch("SYSTEM_TEST_STALL_SECONDS", 600))

  # Raised in the watched thread when its test runs past the limit.
  class Stalled < StandardError; end

  # Minitest hooks: watch from before setup to after teardown. Both lie inside
  # Minitest's exception capture, so the raise always lands as a test error.
  module Hooks
    # @return [void]
    def before_setup
      @stall_watchdog = StallWatchdog.new("#{self.class.name}##{name}").start
      super
    end

    # @return [void]
    def after_teardown
      super
    ensure
      @stall_watchdog&.stop
    end
  end

  # @param name [String] the test's name, for the report
  # @param limit [Numeric] seconds before the watchdog fires
  # @param out [IO] where the report goes
  # @param target [Thread] the thread to raise in
  def initialize(name, limit: LIMIT, out: $stderr, target: Thread.current)
    @name = name
    @limit = limit
    @out = out
    @target = target
    @lock = Mutex.new
    @done = Thread::Queue.new
  end

  # @return [StallWatchdog] self
  def start
    @watcher = Thread.new do
      next if @done.pop(timeout: @limit)

      @lock.synchronize do
        next if @stopped

        @out.puts(report)
        @target.raise(Stalled, "#{@name} ran past #{@limit}s; every thread's backtrace is on stderr")
      end
    end
    self
  end

  # Stops watching. Once it returns, the watchdog raises nothing more.
  #
  # @return [void]
  def stop
    @lock.synchronize { @stopped = true }
    @done.push(true)
    @watcher&.join
  end

  # @return [String] the test's name and every thread's backtrace
  def report
    lines = [ "[stall watchdog] #{@name} still running after #{@limit}s. Every thread:" ]
    Thread.list.each do |thread|
      lines << "-- #{thread.inspect}"
      lines.concat(Array(thread.backtrace).map { "     #{it}" })
    end
    lines.join("\n")
  end
end
