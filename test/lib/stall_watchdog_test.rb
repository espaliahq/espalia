# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/system/stall_watchdog")

class StallWatchdogTest < ActiveSupport::TestCase
  teardown do
    @watchdogs&.each(&:stop)
    StallWatchdog.stalled = false
  end

  should "fail a test that runs past the limit, naming it and printing every thread's backtrace" do
    out = StringIO.new
    watchdog("Frameworks::SomeSystemTest#test_stuck", limit: 0.05, out:).start

    error = assert_raises(StallWatchdog::Stalled) { sleep 5 }

    assert_match "Frameworks::SomeSystemTest#test_stuck ran past 0.05s", error.message
    assert_match "[stall watchdog] Frameworks::SomeSystemTest#test_stuck still running after 0.05s", out.string
    assert_match "-- #{Thread.current.inspect[/#<Thread:0x\h+/]}", out.string
    assert_match "stall_watchdog_test.rb", out.string
  end

  should "stay silent for a test that finishes inside the limit" do
    out = StringIO.new
    watchdog("SomeSystemTest#test_fast", limit: 0.2, out:).start.stop
    sleep 0.3

    assert_empty out.string
  end

  should "end the process when the test is still stuck after the grace period" do
    out = StringIO.new
    exits = Thread::Queue.new
    watchdog("SomeSystemTest#test_wedged", limit: 0.05, grace: 0.05, out:, exit: -> { exits << true }).start

    assert_raises(StallWatchdog::Stalled) { sleep 5 }
    assert exits.pop(timeout: 2)

    assert_match "SomeSystemTest#test_wedged is still stuck 0.05s after it failed; ending the process", out.string
  end

  should "end the process at once when an earlier test in it has stalled" do
    StallWatchdog.stalled = true
    out = StringIO.new
    exits = Thread::Queue.new
    watchdog("SomeSystemTest#test_next", limit: 0.05, out:, exit: -> { exits << true }).start

    assert exits.pop(timeout: 2)

    assert_match "SomeSystemTest#test_next stalled after an earlier test did", out.string
  end

  should "deliver a raise still on its way when the test body ends" do
    edge = watchdog("SomeSystemTest#test_edge", limit: 0.05, out: StringIO.new)
    Thread.handle_interrupt(StallWatchdog::Stalled => :never) do
      edge.start
      sleep 0.3

      assert Thread.pending_interrupt?(StallWatchdog::Stalled)
      assert_raises(StallWatchdog::Stalled) { edge.leave_body }
    end
  end

  context "inside the Minitest hooks" do
    should "turn a stall into an error on that test" do
      result = run_stalling { sleep 5 }

      assert_kind_of StallWatchdog::Stalled, result.failures.first.error
      assert_match "StalledExampleTest#test_stuck", @stderr.string
    end

    should "not let a helper's rescue swallow the stall" do
      result = run_stalling do
        sleep 5
      rescue StandardError
        nil
      end

      assert_kind_of StallWatchdog::Stalled, result.failures.first.error
    end

    should "record a stall that comes during teardown instead of raising it out of the run" do
      result = run_stalling(teardown: -> { sleep 0.3 }) { nil }

      assert_kind_of StallWatchdog::Stalled, result.failures.first.error
      assert_match "StalledExampleTest#test_stuck ran past", result.failures.first.message
    end
  end

  private

  def watchdog(name, **)
    StallWatchdog.new(name, exit: -> { }, **).tap { (@watchdogs ||= []) << it }
  end

  def run_stalling(teardown: -> { }, &body)
    test_class = Class.new(Minitest::Test) do
      include StallWatchdog::Hooks

      def self.name = "StalledExampleTest"

      define_method(:test_stuck, &body)
      define_method(:teardown, &teardown)
    end
    @stderr = StringIO.new
    stub_const(StallWatchdog, :LIMIT, 0.05) do
      $stderr = @stderr
      test_class.new(:test_stuck).run
    ensure
      $stderr = STDERR
    end
  end
end
