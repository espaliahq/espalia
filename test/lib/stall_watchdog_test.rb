# frozen_string_literal: true

require "test_helper"
require Rails.root.join("test/support/system/stall_watchdog")

class StallWatchdogTest < ActiveSupport::TestCase
  should "fail a test that runs past the limit, naming it and printing every thread's backtrace" do
    out = StringIO.new
    watchdog = StallWatchdog.new("Frameworks::SomeSystemTest#test_stuck", limit: 0.05, out:).start

    error = assert_raises(StallWatchdog::Stalled) { sleep 5 }
    watchdog.stop

    assert_match "Frameworks::SomeSystemTest#test_stuck ran past 0.05s", error.message
    assert_match "[stall watchdog] Frameworks::SomeSystemTest#test_stuck still running after 0.05s", out.string
    assert_match "-- #{Thread.current.inspect[/#<Thread:0x\h+/]}", out.string
    assert_match "stall_watchdog_test.rb", out.string
  end

  should "stay silent for a test that finishes inside the limit" do
    out = StringIO.new
    watchdog = StallWatchdog.new("SomeSystemTest#test_fast", limit: 0.2, out:).start
    watchdog.stop
    sleep 0.3

    assert_empty out.string
  end

  should "turn a stall inside the hooks into an error on that test" do
    test_class = Class.new(Minitest::Test) do
      include StallWatchdog::Hooks

      def self.name = "StalledExampleTest"

      def test_stuck = sleep(5)
    end
    stub_const(StallWatchdog, :LIMIT, 0.05) do
      $stderr = StringIO.new
      result = test_class.new(:test_stuck).run

      assert_kind_of StallWatchdog::Stalled, result.failures.first.error
      assert_match "StalledExampleTest#test_stuck", $stderr.string
    ensure
      $stderr = STDERR
    end
  end
end
