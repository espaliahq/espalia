# frozen_string_literal: true

require "open3"
require "test_helper"

# Pins the guards on the workflow that merges Dependabot's PRs unreviewed.
# A broken guard here fails open, so CI is the only place anyone would notice.
class CiWorkflowTest < ActiveSupport::TestCase
  WORKFLOWS = Rails.root.glob(".github/workflows/*.{yml,yaml}").freeze
  AUTO_MERGE_JOB = "dependabot-auto-merge"

  def ci_jobs = YAML.load_file(Rails.root.join(".github/workflows/ci.yml")).fetch("jobs")

  def auto_merge_step(id) = ci_jobs.dig(AUTO_MERGE_JOB, "steps").find { |step| step["id"] == id }

  # Runs an auto-merge step's script with a stub `gh`: each `answers` key is matched against the
  # arguments in order, and its value is printed, or makes `gh` fail when nil. An array answers
  # successive calls in turn, its last entry repeating. Returns [outputs, log, status].
  def run_auto_merge_step(id, answers)
    Dir.mktmpdir do |dir|
      cases = answers.map do |pattern, answer|
        key = "#{dir}/#{pattern.hash.abs}"
        replies = Array.wrap(answer.nil? ? [ nil ] : answer)
        replies.each.with_index(1) { |reply, n| File.write("#{key}.#{n}", reply) unless reply.nil? }
        "  *'#{pattern}'*) n=$(( $(cat '#{key}.count' 2>/dev/null || echo 0) + 1 )); echo \"$n\" > '#{key}.count'; " \
          "[ \"$n\" -gt #{replies.size} ] && n=#{replies.size}; [ -f '#{key}.'\"$n\" ] || exit 1; cat '#{key}.'\"$n\" ;;"
      end
      File.write("#{dir}/gh", "#!/bin/bash\ncase \"$*\" in\n#{cases.join("\n")}\n  *) exit 0 ;;\nesac\n")
      File.write("#{dir}/sleep", "#!/bin/sh\n")
      [ "gh", "sleep" ].each { |name| File.chmod(0o755, "#{dir}/#{name}") }
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "GITHUB_OUTPUT" => "#{dir}/output",
              "REPO" => "example/repo", "PR_NUMBER" => "7", "HEAD_SHA" => "abc" }
      log, status = Open3.capture2e(env, "bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", auto_merge_step(id)["run"])
      [ File.exist?("#{dir}/output") ? File.read("#{dir}/output") : "", log, status ]
    end
  end

  # YAML 1.1 reads a bare `on` key as the boolean true; a quoted one stays a string.
  def triggers(file)
    doc = YAML.load_file(Rails.root.join(".github/workflows", file))
    on = doc.fetch(true) { doc.fetch("on") }
    on.is_a?(Hash) ? on.keys : Array(on)
  end

  # Runs the token gate's script with every input set as for a same-repo PR that has the token,
  # then `overrides`. Returns [outputs, log, status].
  def run_token_gate(**overrides)
    gate, = ci_jobs.dig("mcp-cli-test", "steps")
    Dir.mktmpdir do |dir|
      env = { "GITHUB_OUTPUT" => "#{dir}/output", "HAS_TOKEN" => "true", "IS_FORK_PR" => "false",
              "IS_DEPENDABOT_PR" => "false", "IS_MERGE_GROUP" => "false" }.merge(overrides.stringify_keys)
      log, status = Open3.capture2e(env, "bash", "-e", "-c", gate["run"])
      [ File.exist?("#{dir}/output") ? File.read("#{dir}/output") : "", log, status ]
    end
  end

  context "the Dependabot auto-merge job" do
    should "wait for every other CI job" do
      others = ci_jobs.keys - [ AUTO_MERGE_JOB ]

      assert_equal others.sort, ci_jobs.dig(AUTO_MERGE_JOB, "needs").sort,
        "#{AUTO_MERGE_JOB} must list every CI job under needs:, or Dependabot PRs merge without it"
    end

    should "trust the PR author and repository, never the actor" do
      expected = "github.event_name == 'pull_request' && " \
                 "github.event.pull_request.user.login == 'dependabot[bot]' && " \
                 "github.event.pull_request.head.repo.full_name == github.repository"

      assert_equal expected, ci_jobs.dig(AUTO_MERGE_JOB, "if").squish
    end

    should "act only once every commit is Dependabot's, signed" do
      steps = ci_jobs.dig(AUTO_MERGE_JOB, "steps")
      check, *actions = steps

      assert_equal "commits", check["id"]
      assert_includes check["run"], '.author.login != "dependabot[bot]" or .commit.verification.verified != true'
      assert_includes check["run"], '[ "$total" -gt 250 ]', "GitHub lists at most 250 commits; past that, fail closed"
      actions.each do |step|
        # The merge chains off the queue check, and the dispatch off the merge; both sit behind the trusted check.
        guard = { "merge" => "steps.queue.outputs.direct" }.fetch(step["id"]) do
          step["run"].to_s.include?("gh workflow run ci.yml") ? "steps.merge.outputs.merged" : "steps.commits.outputs.trusted"
        end
        assert_equal "#{guard} == 'true'", step["if"], step["name"]
      end
    end

    should "approve and merge only the head CI tested" do
      script = ci_jobs.dig(AUTO_MERGE_JOB, "steps").pluck("run").join("\n")

      assert_includes script, '-f commit_id="$HEAD_SHA"'
      assert_includes script, '--match-head-commit "$HEAD_SHA"'
      assert_not_includes script, "gh pr review", "gh pr review approves whatever the head is now"
    end

    should "dispatch the main CI run its own GITHUB_TOKEN merge suppresses" do
      doc = YAML.load_file(Rails.root.join(".github/workflows/ci.yml"))
      on = doc.fetch(true) { doc.fetch("on") }
      assert_includes on.keys, "workflow_dispatch",
        "without the trigger the dispatch is refused and no parity run ever meets a Dependabot bump"
      assert_equal "write", ci_jobs.dig(AUTO_MERGE_JOB, "permissions", "actions"),
        "gh workflow run needs actions: write, or every post-merge dispatch 403s"

      steps = ci_jobs.dig(AUTO_MERGE_JOB, "steps")
      merge = steps.find { |step| step["id"] == "merge" }
      assert merge, "the merge step must carry id: merge for the dispatch guard to read"
      assert_match(/if gh pr merge .*; then\n(.*\n)*?\s*MERGED\)\n\s*echo "merged=true"/,
        merge["run"], "merged=true must be written on the success branch, and only once the PR reads as merged")
      assert_includes merge["run"], '[ "$state" = "MERGED" ] && echo "merged=true"',
        "a merge that landed but exited non-zero is still owed its parity run"
      assert_match(/if \[ "\$state" = "MERGED" \]; then\n(.*\n)*?\s*echo "merged=true"/, merge["run"],
        "the final attempt can land while exiting non-zero too; re-check after the loop")
      assert_equal 4, merge["run"].scan("merged=true").length,
        "merged=true written anywhere but a merge, or an accepted merge whose state can't be read, would dispatch without one"
      dispatch = steps.find { |step| step["run"].to_s.include?("gh workflow run ci.yml") }
      assert_equal "steps.merge.outputs.merged == 'true'", dispatch&.dig("if"),
        "the detection run on main must follow every auto-merge"
    end
  end

  context "the Dependabot auto-merge job under a merge queue" do
    should "approve before it looks for a queue, so a person only has to enqueue" do
      ids = ci_jobs.dig(AUTO_MERGE_JOB, "steps").map { |step| step["id"] || step["name"] }

      assert_operator ids.index("Approve the commit that was checked"), :<, ids.index("queue")
      assert_operator ids.index("queue"), :<, ids.index("merge")
    end

    should "leave the PR for a person when main merges through a queue" do
      outputs, log, status = run_auto_merge_step("queue", "rules/branches/main" => "merge_queue\n")

      assert status.success?, log
      assert_not_includes outputs, "direct=true"
      assert_includes log, "a person adds it to the queue"
    end

    should "leave the PR for a person when it cannot read main's rules" do
      outputs, log, status = run_auto_merge_step("queue", "rules/branches/main" => nil)

      assert status.success?, log
      assert_not_includes outputs, "direct=true"
      assert_includes log, "::warning::"
      assert_includes log, "could not read main's rules after 3 attempts"
    end

    should "merge directly when a read of main's rules fails once and the next shows no queue" do
      outputs, log, status = run_auto_merge_step("queue", "rules/branches/main" => [ nil, "" ])

      assert status.success?, log
      assert_includes outputs, "direct=true"
    end

    should "merge directly when main has no queue" do
      outputs, log, status = run_auto_merge_step("queue", "rules/branches/main" => "")

      assert status.success?, log
      assert_includes outputs, "direct=true"
    end

    should "owe no parity run to a PR that still reads as open a minute after the merge" do
      outputs, log, status = run_auto_merge_step("merge", "--json state,headRefOid" => "OPEN abc", "--json state " => "OPEN")

      assert status.success?, log
      assert_not_includes outputs, "merged=true"
      assert_includes log, "::warning::"
      assert_includes log, "still reads as OPEN after a minute"
      assert_includes log, "start the run on main by hand"
    end

    should "keep a PR seen open as open when its later state reads fail" do
      outputs, log, status = run_auto_merge_step("merge", "--json state,headRefOid" => "OPEN abc", "--json state " => [ "OPEN", nil ])

      assert status.success?, log
      assert_not_includes outputs, "merged=true"
      assert_includes log, "still reads as OPEN after a minute"
    end

    should "owe the parity run once the PR reads as merged" do
      outputs, log, status = run_auto_merge_step("merge", "--json state,headRefOid" => "OPEN abc", "--json state " => "MERGED")

      assert status.success?, log
      assert_includes outputs, "merged=true"
    end

    should "warn, and still owe the parity run, when the PR's state can't be read after the merge" do
      outputs, log, status = run_auto_merge_step("merge", "--json state,headRefOid" => "OPEN abc", "--json state " => nil)

      assert status.success?, log
      assert_includes outputs, "merged=true"
      assert_includes log, "::warning::"
      assert_includes log, "Starting the parity run on main anyway"
    end

    should "read every page of main's rules" do
      assert_includes auto_merge_step("queue")["run"], 'gh api --paginate "repos/$REPO/rules/branches/main?per_page=100"'
    end
  end

  context "the mcp-cli-test token gate" do
    should "skip Dependabot PRs by author, before reading the secret's presence" do
      gate, = ci_jobs.dig("mcp-cli-test", "steps")

      assert_equal "token", gate["id"]
      assert_equal "${{ github.event_name == 'pull_request' && github.event.pull_request.user.login == 'dependabot[bot]' }}",
        gate.dig("env", "IS_DEPENDABOT_PR")
      assert_includes gate["run"].lines.first, "$IS_DEPENDABOT_PR",
        "the Dependabot branch must come first, or a Dependabot-scoped secret would hand the token " \
        "to the freshly bumped dependency's own code"
    end

    should "never hand the token to a merge group, and say so" do
      gate, = ci_jobs.dig("mcp-cli-test", "steps")
      assert_equal "${{ github.event_name == 'merge_group' }}", gate.dig("env", "IS_MERGE_GROUP")

      outputs, log, status = run_token_gate(IS_MERGE_GROUP: "true")
      assert status.success?, "a withheld group skips and passes\n#{log}"
      assert_includes outputs, "present=false"
      assert_not_includes outputs, "present=true"
      assert_includes log, "the Claude token is withheld"
    end

    should "hand the token to a same-repo PR's own run" do
      outputs, log, status = run_token_gate

      assert status.success?, log
      assert_includes outputs, "present=true"
    end

    should "withhold the token from every step the gate skips" do
      _gate, *rest = ci_jobs.dig("mcp-cli-test", "steps")

      rest.each do |step|
        assert_equal "steps.token.outputs.present == 'true'", step["if"], step["name"] || step["run"]
      end
    end
  end

  context "a merge queue" do
    should "never have a group's run, or main's, cancelled by a later one" do
      concurrency = YAML.load_file(Rails.root.join(".github/workflows/ci.yml")).fetch("concurrency")

      assert_equal "ci-${{ github.event.pull_request.number || github.run_id }}", concurrency["group"],
        "only a PR's runs may share a group; a run id is unique"
    end

    should "start the workflows whose checks a queued group must report" do
      %w[ci.yml contract.yml].each { |file| assert_includes triggers(file), "merge_group", file }
    end

    should "run the nightly contract verification only on its schedule or by hand" do
      nightly = YAML.load_file(Rails.root.join(".github/workflows/contract.yml")).dig("jobs", "nightly")

      assert_equal "github.event_name == 'schedule' || github.event_name == 'workflow_dispatch'", nightly["if"]
    end

    should "skip the jobs that read a pull request" do
      contract_change = YAML.load_file(Rails.root.join(".github/workflows/contract.yml")).dig("jobs", "contract-change")

      assert_equal "github.event_name == 'pull_request'", contract_change["if"]
      assert ci_jobs.dig(AUTO_MERGE_JOB, "if").start_with?("github.event_name == 'pull_request' &&")
    end
  end

  context "the feedback exchange contract checks" do
    should "take Chip's and our deployed /contract from repository variables, never a hard-coded address" do
      contract_yml = YAML.load_file(Rails.root.join(".github/workflows/contract.yml")).fetch("jobs")
      envs = (ci_jobs.dig("contract", "steps") + contract_yml.values.flat_map { |job| job["steps"] }).filter_map { |step| step["env"] }

      urls = envs.flat_map { |env| env.select { |name, _| name.end_with?("_CONTRACT_URL") }.to_a }
      assert_equal %w[FEEDBACK_EXCHANGE_OWN_CONTRACT_URL FEEDBACK_EXCHANGE_PEER_CONTRACT_URL], urls.map(&:first).uniq.sort
      urls.each { |name, value| assert_equal "${{ vars.#{name} }}", value }
    end
  end

  context "the sharded suites" do
    { "test" => "test", "system-test" => "test:system" }.each do |check, task|
      should "give each #{check} shard its place in the matrix, whatever the list holds" do
        job = ci_jobs.fetch("#{check}-shard")
        run = job["steps"].find { |step| step["run"].to_s.end_with?(" #{task}") }

        assert_equal "${{ strategy.job-index }}/${{ strategy.job-total }}", run.dig("env", "TEST_SHARD"),
          "a number from the list would skip tests when the list repeats one"
        assert_equal false, job.dig("strategy", "fail-fast")
        assert_match(/\A\$\{\{ fromJSON\((?:inputs\.\w+ \|\| )?vars\.CI_(SYSTEM_)?TEST_SHARDS \|\| '\[[\d, ]+\]'\) \}\}\z/, job.dig("strategy", "matrix", "shard"))
      end

      should "report #{check}, the required check, as failed unless every shard passed" do
        job = ci_jobs.fetch(check)
        step, = job["steps"]

        assert_equal "#{check}-shard", job["needs"]
        assert_equal "always()", job["if"], "without it a failed shard skips this job, and a skipped required check passes"
        assert_equal "${{ needs.#{check}-shard.result }}", step.dig("env", "RESULT")
        { "success" => true, "failure" => false, "cancelled" => false, "skipped" => false, "" => false }.each do |result, passes|
          log, status = Open3.capture2e({ "RESULT" => result }, "bash", "-e", "-c", step["run"])
          assert_equal passes, status.success?, "#{result.inspect}: #{log}"
        end
      end
    end
  end

  context "every workflow" do
    should "resolve runner labels from repo variables with a hosted fallback" do
      pattern = /\A\$\{\{ vars\.CI_RUNNER_(PROOF|TEST|SYSTEM_TEST) \|\| 'ubuntu-latest' \}\}\z/

      WORKFLOWS.each do |path|
        YAML.load_file(path).fetch("jobs").each do |name, job|
          assert_match pattern, job.fetch("runs-on").to_s,
            "#{path.basename} › #{name}: a hard-coded runner label queues forever in forks; " \
            "use ${{ vars.CI_RUNNER_* || 'ubuntu-latest' }}"
        end
      end
    end

    should "keep expressions out of shell scripts" do
      offenders = WORKFLOWS.flat_map do |path|
        YAML.load_file(path).fetch("jobs").flat_map do |name, job|
          Array(job["steps"]).filter_map do |step|
            "#{path.basename} › #{name} › #{step['name']}" if step["run"].to_s.include?("${{")
          end
        end
      end

      assert_empty offenders, "pass values through env: and quote \"$VAR\"; ${{ }} in run: is shell injection"
    end

    should "avoid triggers that run with write access on untrusted input" do
      by_file = WORKFLOWS.to_h { |path| [ path.basename.to_s, triggers(path.basename.to_s) ] }

      by_file.each { |file, names| assert_not_empty names, "#{file} declares no triggers" }
      assert_empty by_file.values.flatten & %w[workflow_run pull_request_target issue_comment]
    end
  end
end
