# frozen_string_literal: true

require "test_helper"
require "open3"

class RakeErrorLinesTest < ActiveSupport::TestCase
  SECRET = "fixture-person@example.test"
  FAILING_TASK = "Rake::Task.define_task(boom: :environment) { raise KeyError, #{SECRET.dump} }"
  NO_BACKTRACE_TASKS = {
    "an empty backtrace" => "Rake::Task.define_task(boom: :environment) { raise KeyError, #{SECRET.dump}, [] }",
    "no backtrace" => "Rake::Task.define_task(boom: :environment) { e = KeyError.new(#{SECRET.dump}); def e.backtrace = nil; raise e }"
  }.freeze

  def run_failing_task(log_error_messages:, task: FAILING_TASK)
    env = { "RAILS_ENV" => "test", "LOG_ERROR_MESSAGES" => log_error_messages.to_s }
    _out, err, status = Open3.capture3(env, "bin/rake", "-E", task, "boom", chdir: Rails.root.to_s)
    [ err, status ]
  end

  test "an unrescued error names its class and where it was raised, without its message, and still fails the run" do
    err, status = run_failing_task(log_error_messages: false)

    assert_not status.success?
    assert_match(/^KeyError$/, err)
    assert_match(/:1:in /, err)
    assert_no_match(/#{Regexp.escape(SECRET)}/, err)
  end

  test "an unrescued error carries its message while LOG_ERROR_MESSAGES is on" do
    err, status = run_failing_task(log_error_messages: true)

    assert_not status.success?
    assert_match(/^KeyError: #{Regexp.escape(SECRET)}$/, err)
  end

  [ true, false ].each do |on|
    test "a task that never loads Rails names its error as one that does, with LOG_ERROR_MESSAGES #{on ? 'on' : 'off'}" do
      err, status = run_failing_task(log_error_messages: on, task: "Rake::Task.define_task(:boom) { raise KeyError, #{SECRET.dump} }")

      assert_not status.success?
      assert_match(on ? /^KeyError: #{Regexp.escape(SECRET)}$/ : /^KeyError$/, err)
      assert_no_match(/#{Regexp.escape(SECRET)}/, err) unless on
    end
  end

  NO_BACKTRACE_TASKS.each do |backtrace, task|
    test "an error with #{backtrace} still names its class and fails the run" do
      err, status = run_failing_task(log_error_messages: false, task:)

      assert_not status.success?
      assert_match(/^rake aborted!\nKeyError\n(?!\n)/, err)
      assert_no_match(/#{Regexp.escape(SECRET)}/, err)
      assert_no_match(/NoMethodError/, err)
    end
  end

  test "an error raised inside a gem through bin/rails still names the frame that raised it" do
    env = { "RAILS_ENV" => "test", "LOG_ERROR_MESSAGES" => "false" }
    _out, err, status = Open3.capture3(env, "bin/rails", "db:migrate", "VERSION=not-a-version", chdir: Rails.root.to_s)

    assert_not status.success?
    assert_match(/^RuntimeError\n.+database_tasks\.rb:\d+:in /, err)
    assert_no_match(/not-a-version/, err)
  end
end
