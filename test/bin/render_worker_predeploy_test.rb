# frozen_string_literal: true

require "test_helper"
require "open3"

# Runs the worker's pre-deploy against a stub `bundle` that reports pending
# migrations, or hangs, for as many checks as a test asks. Tests that run it
# without coreutils `timeout` put only the other tools it needs on its PATH.
class RenderWorkerPredeployTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/render-worker-predeploy").to_s
  TOOLS = %w[bash date head sleep tail wc].freeze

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
    assert_match(/each check is cut off at the time left/, out)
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
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    out, status = run_script(pending_checks: 0, limit: 2, stall: true)

    assert_not status.success?
    assert_match(/check was still running/, out)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 30
  end

  should "bound each check with timeout exactly as before" do
    real = real_timeout
    fake_tool("timeout", %(echo "$*" >> "#{@dir}/timeout-calls"\nexec "#{real}" "$@"))

    out, status = run_script(pending_checks: 1)

    assert status.success?, out
    assert_match(/each check is cut off at the time left \(timeout/, out)
    checks = File.readlines(File.join(@dir, "timeout-calls"), chomp: true).grep_v("--version")
    assert_equal 2, checks.size
    checks.each { assert_match(/\A--kill-after=10 \d+ bundle exec bin\/rails deploy:abort_if_pending_migrations\z/, it) }
  end

  should "cut off checks with gtimeout where that is the name coreutils has" do
    real = real_timeout
    fake_tool("gtimeout", %(exec "#{real}" "$@"))

    out, status = run_script(pending_checks: 0, limit: 2, stall: true, path: "#{@dir}:#{tools_without_timeout}")

    assert_equal 1, status.exitstatus, out
    assert_match(/each check is cut off at the time left/, out)
    assert_match(/check was still running/, out)
  end

  should "refuse to start, naming what to install, where there is no timeout or gtimeout" do
    out, status = run_script(pending_checks: 0, path: "#{@dir}:#{tools_without_timeout}")

    assert_equal 1, status.exitstatus
    assert_match(/no timeout or gtimeout command here.*install coreutils \(on macOS: brew install coreutils\)/, out)
    assert_not File.exist?(@calls), "a check ran without a way to cut it off"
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

  def run_script(pending_checks:, limit: 60, stall: false, poll: 0, path: nil)
    real_timeout unless path
    env = { "PATH" => path || "#{@dir}:#{ENV.fetch("PATH")}", "PENDING_CHECKS" => pending_checks.to_s,
            "WORKER_MIGRATION_WAIT_SECONDS" => limit.to_s, "WORKER_MIGRATION_POLL_SECONDS" => poll.to_s,
            "STALL_CHECK" => (stall ? "1" : nil) }
    out, status = Open3.capture2e(env, SCRIPT, chdir: @dir)
    [ out, status ]
  end

  def real_timeout
    executable("timeout") || executable("gtimeout") || skip("needs coreutils timeout, which Linux and the platform have")
  end

  def fake_tool(name, body)
    File.write(File.join(@dir, name), "#!/usr/bin/env bash\n#{body}\n")
    File.chmod(0o755, File.join(@dir, name))
  end

  def tools_without_timeout
    File.join(@dir, "tools").tap do |dir|
      FileUtils.mkdir_p(dir)
      TOOLS.each { File.symlink(executable(it), File.join(dir, it)) unless File.exist?(File.join(dir, it)) }
    end
  end

  def executable(name)
    dirs = %w[/usr/bin /bin] + ENV.fetch("PATH").split(File::PATH_SEPARATOR)
    dirs.map { File.join(it, name) }.find { File.executable?(it) && !File.directory?(it) }
  end
end
