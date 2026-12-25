# frozen_string_literal: true

require "open3"
require "test_helper"

# Pins the guards on the workflow that merges Dependabot's PRs unreviewed.
# A broken guard here fails open, so CI is the only place anyone would notice.
class CiWorkflowTest < ActiveSupport::TestCase
  WORKFLOWS = Rails.root.glob(".github/workflows/*.{yml,yaml}").freeze
  AUTO_MERGE_JOB = "dependabot-auto-merge"

  def ci_jobs = YAML.load_file(Rails.root.join(".github/workflows/ci.yml")).fetch("jobs")

  # YAML 1.1 reads a bare `on` key as the boolean true; a quoted one stays a string.
  def triggers(file)
    doc = YAML.load_file(Rails.root.join(".github/workflows", file))
    on = doc.fetch(true) { doc.fetch("on") }
    on.is_a?(Hash) ? on.keys : Array(on)
  end

  # Runs the token gate's script as a merge group would, with `gh api` answering from `compare`
  # (a Hash for GitHub's compare response, or nil for a failed call). Returns [outputs, log, status].
  def run_token_gate(compare)
    gate, = ci_jobs.dig("mcp-cli-test", "steps")
    Dir.mktmpdir do |dir|
      File.write("#{dir}/compare.json", compare.to_json) if compare
      File.write("#{dir}/gh", compare ? "#!/bin/sh\ncat '#{dir}/compare.json'\n" : "#!/bin/sh\nexit 1\n")
      File.chmod(0o755, "#{dir}/gh")
      env = {
        "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "GITHUB_OUTPUT" => "#{dir}/output", "RUNNER_TEMP" => dir,
        "HAS_TOKEN" => "true", "IS_FORK_PR" => "false", "IS_DEPENDABOT_PR" => "false", "IS_MERGE_GROUP" => "true",
        "BASE_SHA" => "base", "HEAD_SHA" => "head", "REPO" => "example/repo"
      }
      log, status = Open3.capture2e(env, "bash", "-e", "-c", gate["run"])
      [ File.exist?("#{dir}/output") ? File.read("#{dir}/output") : "", log, status ]
    end
  end

  def group(files: [ "app/models/person.rb" ], authors: [ "octocat" ], total: authors.length)
    { total_commits: total, commits: authors.map { |login| { author: login && { login: } } },
      files: files.map { |name| name.is_a?(Hash) ? name : { filename: name } } }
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
        # The dispatch step chains off the merge, whose own guard is the trusted check.
        guard = step["run"].to_s.include?("gh workflow run ci.yml") ? "steps.merge.outputs.merged" : "steps.commits.outputs.trusted"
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
      assert_match(/if gh pr merge .*; then\n\s*echo "merged=true"/, merge["run"],
        "merged=true must be written on the success branch, not unconditionally")
      assert_includes merge["run"], '[ "$state" = "MERGED" ] && echo "merged=true"',
        "a merge that landed but exited non-zero is still owed its parity run"
      assert_match(/if \[ "\$state" = "MERGED" \]; then\n(.*\n)*?\s*echo "merged=true"/, merge["run"],
        "the final attempt can land while exiting non-zero too; re-check after the loop")
      assert_equal 3, merge["run"].scan("merged=true").length,
        "merged=true written anywhere else would dispatch without a merge"
      dispatch = steps.find { |step| step["run"].to_s.include?("gh workflow run ci.yml") }
      assert_equal "steps.merge.outputs.merged == 'true'", dispatch&.dig("if"),
        "the detection run on main must follow every auto-merge"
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

    should "read the merge group's base and head from its event" do
      gate, = ci_jobs.dig("mcp-cli-test", "steps")

      assert_equal "${{ github.event_name == 'merge_group' }}", gate.dig("env", "IS_MERGE_GROUP")
      assert_equal "${{ github.event.merge_group.base_sha }}", gate.dig("env", "BASE_SHA")
      assert_equal "${{ github.event.merge_group.head_sha }}", gate.dig("env", "HEAD_SHA")
    end

    should "pass the token to a merge group that changes no dependency" do
      outputs, log, status = run_token_gate(group)

      assert status.success?, log
      assert_includes outputs, "present=true"
    end

    should "withhold the token from a merge group that holds a dependency change, and say why" do
      {
        "it holds a Dependabot commit" => group(authors: [ "octocat", "dependabot[bot]" ]),
        "it changes a dependency file" => group(files: [ "app/models/person.rb", "Gemfile.lock" ]),
        "it changes a dependency file " => group(files: [ { filename: "vendored.rb", previous_filename: "vendor/javascript/x.js" } ]),
        "it changes a dependency file  " => group(files: [ ".github/workflows/ci.yml" ]),
        "the group is too large" => group(authors: [ "octocat" ], total: 251),
        "the group is too large " => group(files: Array.new(300) { |i| "app/#{i}.rb" }),
        "the group is too large  " => group.except(:files),
        "the group is too large   " => group.except(:commits),
        "GitHub could not compare" => nil
      }.each do |reason, compare|
        outputs, log, status = run_token_gate(compare)

        assert status.success?, "#{reason}: a withheld group skips and passes\n#{log}"
        assert_includes outputs, "present=false", reason
        assert_includes log, "the Claude token is withheld because #{reason.strip}", reason
      end
    end

    should "withhold the token from every step the gate skips" do
      _gate, *rest = ci_jobs.dig("mcp-cli-test", "steps")

      rest.each do |step|
        assert_equal "steps.token.outputs.present == 'true'", step["if"], step["name"] || step["run"]
      end
    end
  end

  context "a merge queue" do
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

  context "every workflow" do
    should "resolve runner labels from repo variables with a hosted fallback" do
      pattern = /\A\$\{\{ vars\.CI_RUNNER_(SMALL|LARGE|XLARGE) \|\| 'ubuntu-latest' \}\}\z/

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
