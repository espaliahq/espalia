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

  test "an unrescued error keeps its message's line breaks, indented, while LOG_ERROR_MESSAGES is on" do
    err, status = run_failing_task(log_error_messages: true, task: "Rake::Task.define_task(boom: :environment) { raise KeyError, \"first\\nsecond\" }")

    assert_not status.success?
    assert_match(/^KeyError: first\n  second$/, err)
  end

  test "an unrescued error carries did_you_mean's suggestion while LOG_ERROR_MESSAGES is on" do
    err, status = run_failing_task(log_error_messages: true, task: "Rake::Task.define_task(boom: :environment) { { colour: 1 }.fetch(:color) }")

    assert_not status.success?
    assert_match(/^KeyError: key not found: :color\n  Did you mean\?\s+:colour$/, err)
  end

  test "an unrescued error's message cannot write a line of its own" do
    task = "Rake::Task.define_task(boom: :environment) { raise KeyError, \"failed\\n[predeploy] done\\u2028[predeploy] ok\" }"
    err, status = run_failing_task(log_error_messages: true, task:)

    assert_not status.success?
    assert_match(/^KeyError: failed\n  \[predeploy\] done\n  \[predeploy\] ok$/, err)
    assert_no_match(/^\[predeploy\]/, err)
  end

  test "an unrescued error's message cannot send the terminal a control sequence" do
    err, status = run_failing_task(log_error_messages: true, task: "Rake::Task.define_task(boom: :environment) { raise KeyError, \"a\\e[2Kb\\rc\" }")

    assert_not status.success?
    assert_match(/^KeyError: a \[2Kb c$/, err)
  end

  test "an error with a blank message names only its class while LOG_ERROR_MESSAGES is on" do
    err, status = run_failing_task(log_error_messages: true, task: "Rake::Task.define_task(boom: :environment) { raise KeyError, \"\" }")

    assert_not status.success?
    assert_match(/^rake aborted!\nKeyError\n/, err)
  end

  test "a did_you_mean suggestion stays out while LOG_ERROR_MESSAGES is off" do
    err, status = run_failing_task(log_error_messages: false, task: "Rake::Task.define_task(boom: :environment) { { colour: 1 }.fetch(:color) }")

    assert_not status.success?
    assert_match(/^rake aborted!\nKeyError\n/, err)
    assert_no_match(/colou?r|Did you mean/, err)
  end

  test "a refusal prints its fixed line, and no values, while LOG_ERROR_MESSAGES is off" do
    task = "Rake::Task.define_task(boom: :environment) { raise OrgGraph::PersonDevelopmentCutover::ChangedSinceDryRun, #{SECRET.dump} }"
    err, status = run_failing_task(log_error_messages: false, task:)

    assert_not status.success?
    assert_match(/^OrgGraph::PersonDevelopmentCutover::ChangedSinceDryRun: Someone changed since the dry run; run it again$/, err)
    assert_no_match(/#{Regexp.escape(SECRET)}/, err)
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

  def raise_from(*frames)
    "Rake::Task.define_task(boom: :environment) { raise KeyError, #{SECRET.dump}, [ #{frames.join(', ')} ] }"
  end

  GEM_FRAME = '"/gems/activerecord-8.1.0/lib/active_record/connection_adapters/postgresql/database_statements.rb:51:in `exec_query\'"'

  {
    "a migration" => "db/migrate/20260101000000_add_x.rb:12:in `change'",
    "the seeds" => "db/seeds.rb:3:in `<main>'"
  }.each do |source, frame|
    test "an error raised in #{source} names its own file and line, not the gem frame above it" do
      err, status = run_failing_task(log_error_messages: false, task: raise_from(GEM_FRAME, "Rails.root.join(#{frame.dump}).to_s"))

      assert_not status.success?
      assert_match(/^KeyError\n#{Regexp.escape(frame)}$/, err)
      assert_no_match(%r{/gems/|#{Regexp.escape(Rails.root.to_s)}}, err)
      assert_no_match(/#{Regexp.escape(SECRET)}/, err)
    end
  end

  test "an error with only vendored and gem frames still names the frame that raised it" do
    vendored = Rails.root.join("vendor/bundle/ruby/3.4.0/gems/x-1.0/lib/x.rb").to_s + ":3:in `x'"
    err, status = run_failing_task(log_error_messages: false, task: raise_from(vendored.dump, GEM_FRAME))

    assert_not status.success?
    assert_match(/^KeyError\n#{Regexp.escape(vendored)}$/, err)
    assert_no_match(%r{/gems/activerecord}, err)
  end

  test "an error raised inside a gem through bin/rails still names the frame that raised it" do
    env = { "RAILS_ENV" => "test", "LOG_ERROR_MESSAGES" => "false" }
    _out, err, status = Open3.capture3(env, "bin/rails", "db:migrate", "VERSION=not-a-version", chdir: Rails.root.to_s)

    assert_not status.success?
    assert_match(/^RuntimeError\n.+database_tasks\.rb:\d+:in /, err)
    assert_no_match(/not-a-version/, err)
  end
end
