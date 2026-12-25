# frozen_string_literal: true

require "test_helper"
require "open3"

class RenderWorkerPredeployTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/render-worker-predeploy").to_s

  setup do
    @dir = Dir.mktmpdir
    @calls = File.join(@dir, "calls")
    File.write(File.join(@dir, "bundle"), <<~SH)
      #!/usr/bin/env bash
      echo "$*" >> "#{@calls}"
      if [ -n "${STALL_CHECK:-}" ]; then sleep 60; fi
      n=$(wc -l < "#{@calls}")
      if [ "$n" -gt "${PENDING_CHECKS:-0}" ]; then exit 0; fi
      echo "You have 1 pending migration"
      exit 1
    SH
    File.chmod(0o755, File.join(@dir, "bundle"))
  end

  teardown { FileUtils.remove_entry(@dir) }

  should "go live at once when no migration is pending" do
    out, status = run_script(pending_checks: 0)

    assert status.success?, out
    assert_equal [ "exec bin/rails deploy:abort_if_pending_migrations" ], File.readlines(@calls, chomp: true)
    assert_match(/each check is cut off at the time left|no timeout command here/, out)
  end

  should "wait until the web pre-deploy has run the release's migrations, and run none itself" do
    out, status = run_script(pending_checks: 2)

    assert status.success?, out
    assert_equal 3, File.readlines(@calls).size
    assert_match(/migrations pending, waiting/, out)
    assert_no_match(/db:(migrate|prepare)/, File.read(SCRIPT))
  end

  should "fail its release when the migrations are still pending at the limit, naming what is pending" do
    out, status = run_script(pending_checks: 1_000, limit: 0)

    assert_not status.success?
    assert_match(/still pending/, out)
    assert_match(/pending migration/, out)
  end

  should "cut off a check that hangs at its own limit, so the platform's cap never has to" do
    skip "needs coreutils timeout, which Linux and the platform have" unless system("command -v timeout > /dev/null")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    out, status = run_script(pending_checks: 0, limit: 2, stall: true)

    assert_not status.success?
    assert_match(/check was still running/, out)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 30
  end

  should "start no check once a wait has used up the time left" do
    out, status = run_script(pending_checks: 1, limit: 1, poll: 5)

    assert_not status.success?, out
    assert_match(/still pending/, out)
    assert_equal 1, File.readlines(@calls).size, "a second check could pass after the limit"
  end

  should "stay under the platform's 30-minute pre-deploy cap by default" do
    assert_operator File.read(SCRIPT)[/WORKER_MIGRATION_WAIT_SECONDS:-(\d+)/, 1].to_i, :<, 30 * 60
  end

  should "be the worker's pre-deploy command" do
    worker = YAML.load_file(Rails.root.join("render.yaml"))["services"].find { it["startCommand"]&.include?("bin/jobs") }

    assert_equal "./bin/render-worker-predeploy", worker["preDeployCommand"]
  end

  private

  def run_script(pending_checks:, limit: 60, stall: false, poll: 0)
    env = { "PATH" => "#{@dir}:#{ENV.fetch("PATH")}", "PENDING_CHECKS" => pending_checks.to_s,
            "WORKER_MIGRATION_WAIT_SECONDS" => limit.to_s, "WORKER_MIGRATION_POLL_SECONDS" => poll.to_s,
            "STALL_CHECK" => (stall ? "1" : nil) }
    out, status = Open3.capture2e(env, SCRIPT, chdir: @dir)
    [ out, status ]
  end
end
