# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/system/stall_watchdog")

class StallWatchdogTest < ActiveSupport::TestCase
  setup { @exits = Thread::Queue.new }
  teardown { @watchdogs&.each(&:stop) }

  should "end the run past the limit, naming the test and printing every thread's backtrace" do
    out = StringIO.new
    watchdog("Frameworks::SomeSystemTest#test_stuck", limit: 0.05, out:).start

    assert @exits.pop(timeout: 2)
    assert_match "[stall watchdog] Frameworks::SomeSystemTest#test_stuck still running after 0.05s; ending the run", out.string
    assert_match "-- #{Thread.current.inspect[/#<Thread:0x\h+/]}", out.string
    assert_match "stall_watchdog_test.rb", out.string
  end

  should "end the run even when it cannot write the report" do
    out = Class.new(StringIO) { def puts(*) = raise(Errno::EPIPE) }.new
    watchdog("SomeSystemTest#test_stuck", limit: 0.05, out:).start

    assert @exits.pop(timeout: 2)
  end

  should "end the run when the report can't be written in time" do
    stuck = Thread::Queue.new
    out = Class.new(StringIO) { define_method(:puts) { |*| stuck.pop } }.new
    watchdog("SomeSystemTest#test_stuck", limit: 0.05, out:, write_seconds: 0.1).start

    assert @exits.pop(timeout: 2)
  ensure
    stuck.close
  end

  should "find the run's other workers among the run's child processes" do
    worker = Process.spawn("sleep", "5")

    stub_const(StallWatchdog, :RUN_PID, Process.pid) do
      assert_includes StallWatchdog.other_workers, worker
    end
  ensure
    Process.kill("KILL", worker)
    Process.wait(worker)
  end

  should "watch nothing when the limit is zero or less" do
    out = StringIO.new
    [ 0, -1 ].each { watchdog("SomeSystemTest#test_debugged", limit: it, out:).start }
    sleep 0.1

    assert_empty out.string
    assert_empty @exits
  end

  should "stay silent for a test that finishes inside the limit" do
    out = StringIO.new
    watchdog("SomeSystemTest#test_fast", limit: 0.2, out:).start.stop
    sleep 0.3

    assert_empty out.string
    assert_empty @exits
  end

  should "watch a test through its teardown from inside the Minitest hooks" do
    test_class = Class.new(Minitest::Test) do
      include StallWatchdog::Hooks

      def self.name = "StalledExampleTest"

      def test_quick = nil

      def teardown = sleep(0.3)
    end
    stderr = StringIO.new
    StallWatchdog.stub(:end_run, -> { @exits << true }) do
      stub_const(StallWatchdog, :LIMIT, 0.05) do
        $stderr = stderr
        test_class.new(:test_quick).run
      ensure
        $stderr = STDERR
      end
    end

    assert @exits.pop(timeout: 2)
    assert_match "StalledExampleTest#test_quick still running", stderr.string
  end

  private

  def watchdog(name, **)
    StallWatchdog.new(name, exit: -> { @exits << true }, **).tap { (@watchdogs ||= []) << it }
  end
end
