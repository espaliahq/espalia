# frozen_string_literal: true

require "open3"
require "test_helper"

# Runs the PR guards' own scripts: bin/check-code-versions against a scratch git repository, and
# the DO NOT MERGE step with a stub `gh`.
class PrGuardsTest < ActiveSupport::TestCase
  SCRIPT = Rails.root.join("bin/check-code-versions").to_s
  PROJECTION = "app/contexts/x/projections/thing.rb"
  QUEUE_REF = "refs/heads/gh-readonly-queue/main/pr-42-#{'a' * 40}".freeze

  def jobs = YAML.load_file(Rails.root.join(".github/workflows/pr-guards.yml")).fetch("jobs")

  def git(*args) = Open3.capture2e("git", *args, chdir: @repo).then { |out, status| status.success? ? out.strip : flunk(out) }

  def commit(message, files, body = "")
    files.each do |path, version|
      FileUtils.mkdir_p(File.dirname("#{@repo}/#{path}"))
      File.write("#{@repo}/#{path}", "class Thing\n  CODE_VERSION = #{version}\n#{body}end\n")
    end
    git("add", "-A")
    git("commit", "-q", "-m", message)
    git("rev-parse", "HEAD")
  end

  def classes(message, versions)
    File.write("#{@repo}/#{PROJECTION}", versions.map { |name, version| "class #{name}\n  CODE_VERSION = #{version}\nend\n" }.join)
    git("commit", "-qam", message)
    git("rev-parse", "HEAD")
  end

  def check(base, head, *commits)
    Open3.capture2e(SCRIPT, base, head, *commits, chdir: @repo)
  end

  setup do
    @repo = Dir.mktmpdir
    git("init", "-q", "-b", "main")
    git("config", "user.email", "ci@example.com")
    git("config", "user.name", "CI")
    @root = commit("start", PROJECTION => 4, "app/contexts/x/projections/other.rb" => 1)
  end

  teardown { FileUtils.remove_entry(@repo) }

  context "bin/check-code-versions" do
    should "pass a CODE_VERSION the PR takes above main's" do
      bump = commit("bump", PROJECTION => 5)

      log, status = check(@root, bump, bump)
      assert status.success?, log
      assert_includes log, "CODE_VERSION 4 -> 5"
    end

    should "fail a PR that takes the same number main took after it branched" do
      bump = commit("bump", { PROJECTION => 5 }, "  def new_column = true\n")
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)

      log, status = check(main, bump, bump)
      assert_not status.success?
      assert_includes log, "it is 5 here and 5 on the branch it merges into"
    end

    should "fail a bump-only PR that takes the same number main took after it branched" do
      bump = commit("bump", PROJECTION => 5)
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)
      git("checkout", "-q", "-")
      git("merge", "-q", "--no-edit", main)
      merged = git("rev-parse", "HEAD")

      [ [ main, bump ], [ main, merged ] ].each do |base, head|
        log, status = check(base, head, bump)
        assert_not status.success?, log
        assert_includes log, "it is 5 here and 5 on the branch it merges into"
      end
    end

    should "pass a projection the PR only created, now identical on the branch it merges into" do
      added = commit("add a projection", "app/contexts/x/projections/new.rb" => 3)
      git("checkout", "-q", "-b", "other", @root)
      main = commit("the same projection, landed first", "app/contexts/x/projections/new.rb" => 3)

      log, status = check(main, added, added)
      assert status.success?, log
      assert_includes log, "same as on the branch it merges into"
    end

    should "pass a projection the PR created, now identical on the branch it merges into, beside a plain bump to another" do
      git("checkout", "-q", "-b", "other", @root)
      main = commit("the same projection, landed first", "app/contexts/x/projections/new.rb" => 3)
      git("checkout", "-q", "main")
      added = commit("add a projection", "app/contexts/x/projections/new.rb" => 3)
      bump = commit("bump another", "app/contexts/x/projections/other.rb" => 2)

      log, status = check(main, bump, bump, added)
      assert status.success?, log
      assert_includes log, "new.rb: same as on the branch it merges into"
    end

    should "fail a projection the PR created, now identical on the branch it merges into, beside a renamed class in another" do
      git("checkout", "-q", "-b", "other", @root)
      main = commit("the same projection, landed first", "app/contexts/x/projections/new.rb" => 3)
      git("checkout", "-q", "main")
      added = commit("add a projection", "app/contexts/x/projections/new.rb" => 3)
      File.write("#{@repo}/app/contexts/x/projections/other.rb", "class Elsewhere\n  CODE_VERSION = 2\nend\n")
      git("commit", "-qam", "rename another's class")
      renamed = git("rev-parse", "HEAD")

      log, status = check(main, renamed, renamed, added)
      assert_not status.success?, log
      assert_includes log, "new.rb"
    end

    should "fail a duplicate bump made while renaming the projection" do
      body = (1..8).map { |n| "  def column_#{n} = true\n" }.join
      commit("grow", { PROJECTION => 4 }, body)
      git("mv", PROJECTION, "app/contexts/x/projections/renamed.rb")
      File.write("#{@repo}/app/contexts/x/projections/renamed.rb", "class Thing\n  CODE_VERSION = 5\n#{body}end\n")
      git("commit", "-qam", "rename and bump")
      moved = git("rev-parse", "HEAD")

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
      assert_not_includes log, "same as on the branch it merges into"
    end

    should "fail a duplicate bump made while moving in a projection git can't follow" do
      FileUtils.mkdir_p("#{@repo}/lib")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  CODE_VERSION = 4\nend\n")
      git("add", "-A")
      git("commit", "-qm", "an old home")
      git("rm", "-q", "lib/thing.rb")
      moved = commit("move it and bump", "app/contexts/x/projections/moved.rb" => 5)

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
      assert_not_includes log, "same as on the branch it merges into"
    end

    should "fail a duplicate bump in a projection the PR moved away in an earlier commit" do
      git("mv", PROJECTION, "app/contexts/x/projections/kept.rb")
      git("commit", "-qm", "move it aside")
      aside = git("rev-parse", "HEAD")
      back = commit("write it again, bumped", PROJECTION => 5)

      log, status = check(back, back, back, aside)
      assert_not status.success?, log
      assert_not_includes log, "same as on the branch it merges into"
    end

    should "fail a duplicate bump in a projection moved in from one whose CODE_VERSION won't parse" do
      FileUtils.mkdir_p("#{@repo}/lib")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  CODE_VERSION = 1_0\nend\n")
      git("add", "-A")
      git("commit", "-qm", "an old home")
      git("rm", "-q", "lib/thing.rb")
      moved = commit("move it and bump", "app/contexts/x/projections/moved.rb" => 5)

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
    end

    should "fail a duplicate bump in a projection moved in from one whose CODE_VERSION the PR removed first" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\nend\n")
      git("commit", "-qam", "drop the version")
      dropped = git("rev-parse", "HEAD")
      git("rm", "-q", PROJECTION)
      moved = commit("move it and bump", "app/contexts/x/projections/moved.rb" => 5)

      log, status = check(moved, moved, moved, dropped)
      assert_not status.success?, log
      assert_not_includes log, "moved.rb: same as on the branch it merges into"
    end

    should "fail a duplicate bump in a projection moved out of a file that keeps another CODE_VERSION" do
      FileUtils.mkdir_p("#{@repo}/lib")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  CODE_VERSION = 4\nend\nclass Other\n  CODE_VERSION = 2\nend\n")
      git("add", "-A")
      git("commit", "-qm", "two classes")
      File.write("#{@repo}/lib/thing.rb", "class Other\n  CODE_VERSION = 2\nend\n")
      git("add", "-A")
      moved = commit("move one out and bump it", "app/contexts/x/projections/moved.rb" => 5)

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
    end

    should "pass a projection the PR created and gave a CODE_VERSION later, now identical on the branch it merges into" do
      FileUtils.mkdir_p("#{@repo}/app/contexts/x/projections")
      File.write("#{@repo}/app/contexts/x/projections/new.rb", "class Thing\nend\n")
      git("add", "-A")
      git("commit", "-qm", "add a projection")
      added = git("rev-parse", "HEAD")
      versioned = commit("give it a version", "app/contexts/x/projections/new.rb" => 1)

      log, status = check(versioned, versioned, versioned, added)
      assert status.success?, log
      assert_includes log, "same as on the branch it merges into"
    end

    should "pass a projection the PR created and renamed, now identical on the branch it merges into" do
      body = (1..8).map { |n| "  def column_#{n} = true\n" }.join
      added = commit("add a projection", { "app/contexts/x/projections/held.rb" => 1 }, body)
      git("mv", "app/contexts/x/projections/held.rb", "app/contexts/x/projections/upcoming.rb")
      git("commit", "-qm", "rename it")
      renamed = git("rev-parse", "HEAD")
      git("checkout", "-q", "-b", "other", @root)
      main = commit("the same projection, landed first", { "app/contexts/x/projections/upcoming.rb" => 1 }, body)

      log, status = check(main, renamed, renamed, added)
      assert status.success?, log
      assert_includes log, "upcoming.rb: same as on the branch it merges into"
    end

    should "fail a duplicate bump in a projection main renamed first, and the PR renamed the same way" do
      body = (1..8).map { |n| "  def column_#{n} = true\n" }.join
      start = commit("a projection", { "app/contexts/x/projections/old.rb" => 4 }, body)
      git("mv", "app/contexts/x/projections/old.rb", "app/contexts/x/projections/new.rb")
      File.write("#{@repo}/app/contexts/x/projections/new.rb", "class Thing\n  CODE_VERSION = 5\n#{body}end\n")
      git("commit", "-qam", "rename and bump")
      mine = git("rev-parse", "HEAD")
      git("checkout", "-q", "-b", "other", start)
      git("mv", "app/contexts/x/projections/old.rb", "app/contexts/x/projections/new.rb")
      File.write("#{@repo}/app/contexts/x/projections/new.rb", "class Thing\n  CODE_VERSION = 5\n#{body}end\n")
      git("commit", "-qam", "someone else's rename and bump")
      main = git("rev-parse", "HEAD")
      git("checkout", "-q", "main")
      git("merge", "-q", "--no-edit", main)
      merged = git("rev-parse", "HEAD")

      [ mine, merged ].each do |head|
        log, status = check(main, head, mine)
        assert_not status.success?, log
        assert_not_includes log, "new.rb: same as on the branch it merges into"
      end
    end

    should "fail a duplicate bump in a projection moved out of a file that gains another CODE_VERSION" do
      FileUtils.mkdir_p("#{@repo}/lib")
      body = (1..6).map { |n| "  def column_#{n} = true\n" }.join
      klass = ->(name, version) { "class #{name}\n  # Bump when reset! changes.\n  CODE_VERSION = #{version}\nend\n" }
      File.write("#{@repo}/lib/thing.rb", "#{klass.("Thing", 4)}#{body}#{klass.("Other", 2)}")
      git("add", "-A")
      git("commit", "-qm", "two classes")
      File.write("#{@repo}/lib/thing.rb", "#{klass.("Other", 2)}#{body}#{klass.("Third", 1)}")
      git("add", "-A")
      moved = commit("move one out, add another, bump", "app/contexts/x/projections/moved.rb" => 5)

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
    end

    should "fail a duplicate bump in a projection whose class a file swapped for another, value unchanged" do
      File.write("#{@repo}/app/contexts/x/projections/kept.rb", "class Thing\n  CODE_VERSION = 4\nend\n")
      git("add", "-A")
      git("commit", "-qm", "a projection")
      File.write("#{@repo}/app/contexts/x/projections/kept.rb", "class Other\n  CODE_VERSION = 4\nend\n")
      git("add", "-A")
      moved = commit("swap the class out, bump it elsewhere", "app/contexts/x/projections/moved.rb" => 5)

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
    end

    should "fail a duplicate bump in a projection moved out of a file too large for one pipe read" do
      FileUtils.mkdir_p("#{@repo}/lib")
      filler = "  # #{'x' * 70}\n" * 2_000
      File.write("#{@repo}/lib/big.rb", "class Thing\n  CODE_VERSION = 4\nend\n#{filler}")
      git("add", "-A")
      git("commit", "-qm", "a large file")
      File.write("#{@repo}/lib/big.rb", filler)
      git("add", "-A")
      moved = commit("move it out and bump", "app/contexts/x/projections/moved.rb" => 5)

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
    end

    should "fail a duplicate bump in a projection moved out of a file with an unusual name" do
      FileUtils.mkdir_p("#{@repo}/lib")
      [ "lib/projeção.rb", ":legacy.rb" ].each do |path|
        git("checkout", "-q", "-B", "case", @root)
        File.write("#{@repo}/#{path}", "class Thing\n  CODE_VERSION = 4\nend\n")
        git("add", "-A")
        git("commit", "-qm", "a projection")
        File.delete("#{@repo}/#{path}")
        git("add", "-A")
        moved = commit("move it out and bump", "app/contexts/x/projections/moved.rb" => 5)

        log, status = check(moved, moved, moved)
        assert_not status.success?, "#{path}: #{log}"
      end
    end

    should "fail a duplicate bump moved out of a binary-looking file the PR re-added and main holds" do
      FileUtils.mkdir_p("#{@repo}/lib")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  CODE_VERSION = 4\nend\n# \0\n")
      git("add", "-A")
      git("commit", "-qm", "a projection")
      git("checkout", "-q", "-b", "pr")
      File.delete("#{@repo}/lib/thing.rb")
      git("add", "-A")
      git("commit", "-qm", "delete it")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  CODE_VERSION = 4\n  # \0\nend\n")
      git("add", "-A")
      git("commit", "-qm", "re-add it")
      File.write("#{@repo}/lib/thing.rb", "# \0\n")
      git("add", "-A")
      moved = commit("move it out and bump", "app/contexts/x/projections/moved.rb" => 5)
      commits = git("rev-list", "--no-merges", "main..pr").split

      log, status = check(moved, moved, *commits)
      assert_not status.success?, log
    end

    should "fail a duplicate bump moved out behind a CODE_VERSION line that carries code" do
      FileUtils.mkdir_p("#{@repo}/lib")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  # Bump when reset! changes.\n  CODE_VERSION = 4\nend\n")
      git("add", "-A")
      git("commit", "-qm", "a projection")
      git("checkout", "-q", "-b", "pr")
      File.delete("#{@repo}/lib/thing.rb")
      git("add", "-A")
      git("commit", "-qm", "delete it")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  # Bump when reset! changes.\n  CODE_VERSION = 4\nend\n")
      git("add", "-A")
      git("commit", "-qm", "re-add it")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  # Bump when reset! changes.\n  CODE_VERSION = 4; end; class Renamed\nend\n")
      git("add", "-A")
      moved = commit("move it out and bump", "app/contexts/x/projections/moved.rb" => 5)
      commits = git("rev-list", "--no-merges", "main..pr").split

      log, status = check(moved, moved, *commits.reject { |c| c == commits.last })
      assert_not status.success?, log
    end

    should "fail a duplicate bump in a projection whose path has a space" do
      start = commit("a projection", "app/contexts/x/projections/my thing.rb" => 4)
      bump = commit("bump", "app/contexts/x/projections/my thing.rb" => 5)
      git("checkout", "-q", "-b", "other", start)
      main = commit("someone else's bump", "app/contexts/x/projections/my thing.rb" => 5)

      log, status = check(main, bump, bump)
      assert_not status.success?, log
      assert_includes log, "it is 5 here and 5 on the branch it merges into"
    end

    should "fail a created projection identical to the branch it merges into when its value can't be read" do
      added = commit("add a projection", "app/contexts/x/projections/new.rb" => "1_0")
      git("checkout", "-q", "-b", "other", @root)
      main = commit("the same projection", "app/contexts/x/projections/new.rb" => "1_0")

      log, status = check(main, added, added)
      assert_not status.success?, log
    end

    should "fail when it cannot read a PR commit's parent" do
      parent = commit("bump", PROJECTION => 5)
      bump = commit("bump again", PROJECTION => 6)
      File.delete("#{@repo}/.git/objects/#{parent[0, 2]}/#{parent[2..]}")

      _log, status = check(bump, bump, bump)
      assert_not status.success?
    end

    should "fail when it cannot read a file a PR commit changed" do
      FileUtils.mkdir_p("#{@repo}/lib")
      File.write("#{@repo}/lib/thing.rb", "class Thing\n  CODE_VERSION = 4\nend\n")
      git("add", "-A")
      git("commit", "-qm", "a projection")
      blob = git("rev-parse", "HEAD:lib/thing.rb")
      File.delete("#{@repo}/lib/thing.rb")
      git("add", "-A")
      moved = commit("move it out and bump", "app/contexts/x/projections/moved.rb" => 5)
      File.delete("#{@repo}/.git/objects/#{blob[0, 2]}/#{blob[2..]}")

      log, status = check(moved, moved, moved)
      assert_not status.success?, log
    end

    should "fail a duplicate bump to a second CODE_VERSION in a file" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 4\nend\nclass Other\n  CODE_VERSION = 7\nend\n")
      git("commit", "-qam", "a second class")
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 4\nend\nclass Other\n  CODE_VERSION = 8\nend\n")
      git("commit", "-qam", "bump the second")
      bump = git("rev-parse", "HEAD")

      log, status = check(bump, bump, bump)
      assert_not status.success?, log
    end

    should "pass a bump to the second of two CODE_VERSIONs in a file" do
      base = classes("two classes", "Thing" => 4, "Other" => 7)
      bump = classes("bump the second", "Thing" => 4, "Other" => 8)

      log, status = check(base, bump, bump)
      assert status.success?, log
      assert_includes log, "CODE_VERSION 2 of 2 7 -> 8"
    end

    should "fail the second of two CODE_VERSIONs taking the number main took after it branched" do
      base = classes("two classes", "Thing" => 4, "Other" => 7)
      bump = classes("bump the second", "Thing" => 4, "Other" => 8)
      git("checkout", "-q", "-b", "other", base)
      main = classes("someone else's bump", "Thing" => 4, "Other" => 8)

      log, status = check(main, bump, bump)
      assert_not status.success?, log
      assert_includes log, "changes CODE_VERSION 2 of 2, but it is 8 here and 8 on the branch it merges into"
    end

    should "fail a PR that lowers the second of two CODE_VERSIONs" do
      base = classes("two classes", "Thing" => 4, "Other" => 7)
      lowered = classes("lower the second", "Thing" => 4, "Other" => 6)

      log, status = check(base, lowered, lowered)
      assert_not status.success?, log
      assert_includes log, "it is 6 here and 7 on the branch it merges into"
    end

    should "count a swap of two CODE_VERSIONs as a change to both" do
      base = classes("two classes", "Thing" => 4, "Other" => 7)
      swapped = classes("swap them", "Thing" => 7, "Other" => 4)

      log, status = check(base, swapped, swapped)
      assert_not status.success?, log
      assert_includes log, "CODE_VERSION 1 of 2 4 -> 7"
      assert_includes log, "changes CODE_VERSION 2 of 2, but it is 4 here and 7 on the branch it merges into"
    end

    should "fail a PR that adds a second class with a CODE_VERSION to a projection file" do
      added = classes("a second class", "Thing" => 4, "Other" => 1)

      log, status = check(@root, added, added)
      assert_not status.success?, log
      assert_includes log, "holds 2 CODE_VERSION lines here and 1 on the branch it merges into"
      assert_includes log, "its own file"
    end

    should "fail a bump whose position main shifted by adding a class above it" do
      bump = commit("bump", PROJECTION => 5)
      git("checkout", "-q", "-b", "other", @root)
      main = classes("a class above", "Above" => 9, "Thing" => 4)
      git("checkout", "-q", "-")
      git("merge", "-q", "--no-edit", main)
      merged = git("rev-parse", "HEAD")

      log, status = check(main, merged, bump)
      assert_not status.success?, log
      assert_includes log, "changes CODE_VERSION 1 of 2, but it is 9 here and 9 on the branch it merges into"
    end

    should "fail a PR that moves a class out of a two-class file with a message of its own" do
      base = classes("two classes", "Thing" => 4, "Other" => 7)
      File.write("#{@repo}/app/contexts/x/projections/other_thing.rb", "class Other\n  CODE_VERSION = 7\nend\n")
      git("add", "-A")
      moved = classes("give Other its own file", "Thing" => 4)

      log, status = check(base, moved, moved)
      assert_not status.success?, log
      assert_includes log, "holds 1 CODE_VERSION lines here and 2 on the branch it merges into, so the check can't match them by position"
    end

    should "pass a PR that adds a class to a projection file and moves it out again" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 4\n  def new_column = true\nend\nclass Other\n  CODE_VERSION = 1\nend\n")
      git("commit", "-qam", "a second class")
      added = git("rev-parse", "HEAD")
      moved = commit("give Other its own file", { PROJECTION => 4, "app/contexts/x/projections/other_thing.rb" => 1 }, "  def new_column = true\n")

      log, status = check(@root, moved, added, moved)
      assert status.success?, log
    end

    should "fail a duplicate bump made while a class was added and moved out again" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 5\nend\nclass Other\n  CODE_VERSION = 1\nend\n")
      git("commit", "-qam", "bump and a second class")
      added = git("rev-parse", "HEAD")
      moved = commit("give Other its own file", PROJECTION => 5, "app/contexts/x/projections/other_thing.rb" => 1)
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)

      log, status = check(main, moved, added, moved)
      assert_not status.success?, log
      assert_includes log, "it is 5 here and 5 on the branch it merges into"
    end

    should "fail a PR that creates a projection file holding two CODE_VERSIONs" do
      File.write("#{@repo}/app/contexts/x/projections/pair.rb", "class A\n  CODE_VERSION = 1\nend\nclass B\n  CODE_VERSION = 1\nend\n")
      git("add", "-A")
      git("commit", "-qm", "two classes in a new file")
      created = git("rev-parse", "HEAD")

      log, status = check(@root, created, created)
      assert_not status.success?, log
      assert_includes log, "pair.rb holds 2 CODE_VERSION lines. Give each projection class with a CODE_VERSION its own file."
    end

    should "fail a PR that creates a projection file with a CODE_VERSION it cannot read" do
      File.write("#{@repo}/app/contexts/x/projections/odd.rb", "class Thing\n  CODE_VERSION = 1_0\nend\n")
      git("add", "-A")
      git("commit", "-qm", "an odd literal in a new file")
      created = git("rev-parse", "HEAD")

      log, status = check(@root, created, created)
      assert_not status.success?, log
      assert_includes log, "Could not read CODE_VERSION in app/contexts/x/projections/odd.rb"
    end

    should "fail a PR that adds two classes with a CODE_VERSION to a projection file that had none" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\nend\n")
      git("commit", "-qam", "no version yet")
      bare = git("rev-parse", "HEAD")
      added = classes("two classes", "Thing" => 1, "Other" => 1)

      log, status = check(bare, added, added)
      assert_not status.success?, log
      assert_includes log, "thing.rb holds 2 CODE_VERSION lines. Give each projection class with a CODE_VERSION its own file."
    end

    should "pass a PR that repairs a CODE_VERSION the branch's copy cannot read" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 1_0\nend\n")
      git("commit", "-qam", "odd literal")
      odd = git("rev-parse", "HEAD")
      repaired = commit("repair it", PROJECTION => 11)

      log, status = check(odd, repaired, repaired)
      assert status.success?, log
      assert_includes log, "CODE_VERSION added at 11"
    end

    should "pass a CODE_VERSION that goes round three steps back to the branch's value" do
      steps = [ 5, 6, 4 ].map { |version| commit("take #{version}", PROJECTION => version) }

      log, status = check(@root, steps.last, *steps)
      assert status.success?, log
      assert_includes log, "same as on the branch it merges into"
    end

    should "fail three steps that end on the number main took after it branched" do
      steps = [ 5, 6, 5 ].map { |version| commit("take #{version}", PROJECTION => version) }
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)

      log, status = check(main, steps.last, *steps)
      assert_not status.success?, log
      assert_includes log, "it is 5 here and 5 on the branch it merges into"
    end

    should "pass a projection the PR created and bumped, now identical on the branch it merges into" do
      added = commit("add a projection", "app/contexts/x/projections/new.rb" => 3)
      bumped = commit("bump it", "app/contexts/x/projections/new.rb" => 4)

      log, status = check(bumped, bumped, bumped, added)
      assert status.success?, log
      assert_includes log, "same as on the branch it merges into"
    end

    should "fail a duplicate bump hidden among changes a merged branch undid" do
      bump = commit("bump", PROJECTION => 5)
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)
      git("checkout", "-q", "-b", "side")
      up = commit("try 6", PROJECTION => 6)
      down = commit("back to 5", PROJECTION => 5)
      git("checkout", "-q", "main")
      git("merge", "-q", "--no-edit", down)
      merged = git("rev-parse", "HEAD")

      log, status = check(main, merged, down, up, bump)
      assert_not status.success?, log
    end

    should "pass a PR that bumps a CODE_VERSION and sets it back" do
      bump = commit("bump", PROJECTION => 5)
      revert = commit("set it back", PROJECTION => 4)

      log, status = check(@root, revert, revert, bump)
      assert status.success?, log
      assert_includes log, "same as on the branch it merges into"
    end

    should "pass a PR that bumps and sets back a CODE_VERSION after merging a main that bumped it" do
      bump = commit("bump", PROJECTION => 5)
      revert = commit("set it back", PROJECTION => 4)
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)
      git("checkout", "-q", "-")
      git("merge", "-q", "--no-edit", "-X", "theirs", main)
      merged = git("rev-parse", "HEAD")

      log, status = check(main, merged, revert, bump)
      assert status.success?, log
    end

    should "pass a projection identical to the branch it merges into, whatever the PR's commits did to it" do
      added = commit("add a projection", "app/contexts/x/projections/new.rb" => 3)
      git("checkout", "-q", "-b", "other", @root)
      main = commit("the same projection, split out first", "app/contexts/x/projections/new.rb" => 3)
      git("checkout", "-q", "-")
      git("merge", "-q", "--no-edit", main)
      later = commit("bump it on the way", "app/contexts/x/projections/new.rb" => 4)
      back = commit("match main", "app/contexts/x/projections/new.rb" => 3)

      log, status = check(main, back, back, later, added)
      assert status.success?, log
      assert_includes log, "same as on the branch it merges into"
    end

    should "fail a PR that sets back its bump after merging a main that took the same bump" do
      bump = commit("bump", { PROJECTION => 5 }, "  def new_column = true\n")
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)
      git("checkout", "-q", "-")
      git("merge", "-q", "--no-edit", "-X", "ours", main)
      back = commit("set it back", { PROJECTION => 4 }, "  def new_column = true\n")

      log, status = check(main, back, back, bump)
      assert_not status.success?, log
      assert_includes log, "it is 4 here and 5 on the branch it merges into"
    end

    should "fail a PR that bumps and sets back a CODE_VERSION in a file it changes otherwise" do
      bump = commit("bump", { PROJECTION => 5 }, "  def new_column = true\n")
      back = commit("set it back", { PROJECTION => 4 }, "  def new_column = true\n")

      log, status = check(@root, back, back, bump)
      assert_not status.success?, log
      assert_includes log, "it is 4 here and 4 on the branch it merges into"
    end

    should "fail a CODE_VERSION line it cannot read on either side of a commit" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 1_0\nend\n")
      git("commit", "-qam", "odd literal")
      odd = git("rev-parse", "HEAD")
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 1_1\nend\n")
      git("commit", "-qam", "odd bump")
      bump = git("rev-parse", "HEAD")

      log, status = check(odd, bump, bump)
      assert_not status.success?, log
      assert_includes log, "Could not read CODE_VERSION"
    end

    should "fail a duplicate change between CODE_VERSION values it cannot read" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 1_0\nend\n")
      git("commit", "-qam", "odd literal")
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 1_1\nend\n")
      git("commit", "-qam", "odd bump")
      bump = git("rev-parse", "HEAD")

      log, status = check(bump, bump, bump)
      assert_not status.success?, log
      assert_not_includes log, "same as on the branch it merges into"
    end

    should "pass a PR that only adds a comment to a CODE_VERSION line" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 4 # reads the new column\nend\n")
      git("commit", "-qam", "explain the version")
      noted = git("rev-parse", "HEAD")

      log, status = check(@root, noted, noted)
      assert status.success?, log
    end

    should "pass a PR that only re-indents a CODE_VERSION line" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n    CODE_VERSION = 4\nend\n")
      git("commit", "-qam", "re-indent")
      moved = git("rev-parse", "HEAD")

      log, status = check(@root, moved, moved)
      assert status.success?, log
    end

    should "fail a bump once the PR has merged a main that holds the same bump" do
      bump = commit("bump", { PROJECTION => 5 }, "  def new_column = true\n")
      git("checkout", "-q", "-b", "other", @root)
      main = commit("someone else's bump", PROJECTION => 5)
      git("checkout", "-q", "-")
      git("merge", "-q", "--no-edit", "-X", "ours", main)
      merged = git("rev-parse", "HEAD")

      log, status = check(main, merged, bump)
      assert_not status.success?
      assert_includes log, "it is 5 here and 5 on the branch it merges into"
    end

    should "fail a CODE_VERSION the PR lowers" do
      bump = commit("lower", PROJECTION => 3)

      assert_not check(@root, bump, bump).last.success?
    end

    should "ignore a CODE_VERSION only the branch it merges into changed" do
      git("checkout", "-q", "-b", "other")
      unrelated = commit("unrelated", "app/contexts/x/projections/other.rb" => 1, "README" => 0)
      git("checkout", "-q", "main")
      main = commit("main's bump", PROJECTION => 5)

      log, status = check(main, unrelated, unrelated)
      assert status.success?, log
    end

    should "pass a new projection, which has nothing to compare with" do
      added = commit("new", "app/contexts/x/projections/new.rb" => 1)

      log, status = check(@root, added, added)
      assert status.success?, log
    end

    should "pass a CODE_VERSION added to a projection that had none" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\nend\n")
      git("commit", "-qam", "drop it")
      without = git("rev-parse", "HEAD")
      added = commit("add it", PROJECTION => 1)

      log, status = check(without, added, added)
      assert status.success?, log
      assert_includes log, "CODE_VERSION added at 1"
    end

    should "fail a PR that removes a CODE_VERSION" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\nend\n")
      git("commit", "-qam", "drop it")
      dropped = git("rev-parse", "HEAD")

      log, status = check(@root, dropped, dropped)
      assert_not status.success?
      assert_includes log, "Could not read CODE_VERSION"
    end

    should "read a CODE_VERSION with a comment after it" do
      File.write("#{@repo}/#{PROJECTION}", "class Thing\n  CODE_VERSION = 5 # new column\nend\n")
      git("commit", "-qam", "bump with a reason")
      bump = git("rev-parse", "HEAD")

      log, status = check(@root, bump, bump)
      assert status.success?, log
      assert_includes log, "CODE_VERSION 4 -> 5"
    end

    should "fail on a commit it cannot read" do
      log, status = check(@root, @root, "f" * 40)
      assert_not status.success?
      assert_includes log, "Could not read commit"
    end

    should "skip the PR's merge commits" do
      git("checkout", "-q", "-b", "other")
      theirs = commit("theirs", PROJECTION => 5)
      git("checkout", "-q", "main")
      git("merge", "-q", "--no-ff", "-m", "merge", theirs)
      merge = git("rev-parse", "HEAD")

      log, status = check(theirs, merge, merge)
      assert status.success?, log
    end

    should "list every commit of a long PR in a group" do
      assert_includes jobs.dig("code-version", "steps")[1]["run"], 'gh api --paginate "repos/$REPO/pulls/$number/commits?per_page=100"'
    end

    should "fail on a revision it cannot read" do
      assert_not check("0" * 40, @root, @root).last.success?
    end
  end

  context "the code-version job" do
    should "check out the head with full history, to compare across commits" do
      checkout = jobs.dig("code-version", "steps").first

      assert_equal 0, checkout.dig("with", "fetch-depth")
      assert_equal "${{ github.event.pull_request.head.sha || github.event.merge_group.head_sha }}", checkout.dig("with", "ref")
    end

    should "fail a merge group whose branch names no PR, before reading anything" do
      log, status = run_step(jobs.dig("code-version", "steps")[1], { "EVENT" => "merge_group", "HEAD_REF" => "refs/heads/elsewhere" })

      assert_not status.success?
      assert_includes log, "Could not read the PR number"
    end

    should "fail a merge group the queue adds as more than one commit" do
      [ "REBASE", "" ].each do |method|
        log, status = run_step(jobs.dig("code-version", "steps")[1], { "EVENT" => "merge_group", "HEAD_REF" => QUEUE_REF, "BASE_REF" => "refs/heads/main" },
                               gh: method.empty? ? "[]" : [ { type: "merge_queue", parameters: { merge_method: method } } ].to_json)

        assert_not status.success?, method
        assert_includes log, "This check needs MERGE or SQUASH", method
      end
    end
  end

  context "the do-not-merge job" do
    should "fail a PR whose title or body says do not merge, in any case" do
      [ "[DO NOT MERGE] Spike\nNotes.", "Spike\nDo not merge until #12 lands" ].each do |text|
        log, status = do_not_merge(text)

        assert_not status.success?, text
        assert_includes log, "PR #7's title or description says DO NOT MERGE"
      end
    end

    should "ask GitHub for the title and the body" do
      assert_includes jobs.dig("do-not-merge", "steps").first["run"], %q(--jq '.user.login + "\n" + .title + "\n" + (.body // "")')
    end

    should "ignore the phrase inside a bot's summary of the PR" do
      text = "Guard\nReady.\n<!-- This is an auto-generated comment: release notes by coderabbit.ai -->\n" \
             "A PR saying DO NOT MERGE now fails.\n<!-- end of auto-generated comment: release notes by coderabbit.ai -->\n" \
             "<!-- codesmith:footer -->\ndo not merge\n<!-- /codesmith:footer -->\n"
      log, status = do_not_merge(text)

      assert status.success?, log
      assert_not do_not_merge("#{text}DO NOT MERGE\n").last.success?, "the author's own words after the summary still count"
    end

    should "keep the author's words around a bot's marker that never closes or shares their line" do
      [
        "Guard\n<!-- This is an auto-generated comment: release notes by coderabbit.ai -->\nsummary\nDO NOT MERGE until #12 lands\n",
        "Guard\n<!-- codesmith:footer -->\nfooter\n<!-- /codesmith:footer --> DO NOT MERGE\n",
        "Guard\nDO NOT MERGE <!-- codesmith:footer -->\nfooter\n<!-- /codesmith:footer -->\n",
        "Guard\n<!-- This is an auto-generated comment: x -->\nDO NOT MERGE\n<!-- end of auto-generated comment: x -->\n"
      ].each do |text|
        assert_not do_not_merge(text).last.success?, text
      end
    end

    should "pass a PR that names the check in backticks, and fail one that writes it bare" do
      log, status = do_not_merge("ci: say what `do-not-merge` reads\nThe `do-not-merge` check now reads the title alone.")
      assert status.success?, log
      log, status = do_not_merge("ci: say what do-not-merge reads")
      assert_not status.success?
      assert_includes log, "write it in backticks: `do-not-merge`"
    end

    should "pass words that only meet across a list item, a paragraph or a word" do
      [ "Spike\nThings I did not do\n- Not merged: the old migration", "Spike\nI'll do\n\nnot merge X",
        "Spike\nUndo\nnot merged yet", "Do\nnot merge words from the title into the body",
        "Notes\n## Left to do\nNot merged: the old migration", "Spike\nWhat I'll do\n---\nnot merged yet",
        "Spike\nStill to do - not merged: the cleanup PR", "Spike\nLeft to do\n> Not merged upstream yet",
        "Spike\nStill to do\n<!-- codesmith:footer -->\nx\n<!-- /codesmith:footer -->\nnot merged: X",
        "Spike\n```yaml\njobs:\n  do-not-merge:\n```", "Spike\n```\nwe do\nnot merge here\n```",
        "Spike\nThe `do_not_merge` helper now takes an author", "Spike\nLeft to do\nNot merged: the old migration",
        "Spike\n`do_not_merge(text, author:)` now takes the author",
        "Spike\nBuilds on [the branch](https://github.com/example/repo/tree/claude/do-not-merge-spellings)",
        "Spike\nStacked on `claude/do-not-merge-spellings`", "Spike\nSee `jobs.do-not-merge`",
        "Spike\nBuilds on [base](../tree/claude/do-not-merge-spellings)" ].each do |text|
        log, status = do_not_merge(text)
        assert status.success?, "#{text}: #{log}"
      end
    end

    should "fail the phrase in its common spellings, and wrapped across a line" do
      [ "DO-NOT-MERGE: spike", "Spike\ndo_not_merge", "Spike\nDo  not   merge yet", "Spike\nPlease do\nnot merge",
        "Spike\n> Please do\n> not merge until #12 lands", "Spike\ndo not merge\n#{"filler line\n" * 3_000}",
        "Spike\n```\ncode\n```\nDo not merge yet", "Spike: `DO-NOT-MERGE` until #12 lands", "[WIP/DO NOT MERGE] spike",
        "Spike\nhold/do not merge until #12", "Spike\nhold/DO-NOT-MERGE until #12",
        "Spike\nUses `foo`. DO NOT MERGE: the do-not-merge check is broken, see `bar`.",
        "Spike\nNeeds `#12`; do_not_merge until `x` ships", "[wip/do-not-merge] spike", "Spike\nwip/do_not_merge",
        "Spike\nUses `foo. DO NOT MERGE: the do-not-merge check is broken, see `bar`.",
        "Spike\n`DO NOT MERGE until the do-not-merge check is fixed`",
        "Spike\nBlocked by https://github.com/o/r/pull/12\u2014do not merge until it lands",
        "Spike\n```rails test```\nDo not merge until #12 lands", "Spike\n~~~\n```\n~~~\nDo not merge",
        "Spike\n````\n```\nstill code\n````\nDo not merge", "Spike\n```\n> ```\n```\nDo not merge until #12 lands",
        "Spike\n> ```\n> code\n\nDo not merge", "Spike\n- ```sh\n  bin/rails test\n  ```\n\nDo not merge until #12 lands" ].each do |text|
        assert_not do_not_merge(text).last.success?, text
      end
    end

    should "pair code spans by the length of their backtick runs, as Markdown does" do
      [ "Spike\nThe ``a`b`` helper sits beside the `do-not-merge` check",
        "Spike\nType ``` to open a block; `do-not-merge` reads past it",
        "Spike\nA stray `` before `do-not-merge` pairs with nothing",
        "Spike\nName it as `` `do-not-merge` `` in a guide",
        "Spike\nAn escaped \\` stays text before `do-not-merge`",
        "Spike\nA path ending C:\\\\`do-not-merge` keeps its span" ].each do |text|
        log, status = do_not_merge(text)
        assert status.success?, "#{text}: #{log}"
      end
      [ "Spike\nA stray ``` and then do not merge", "Spike\n``DO NOT MERGE``",
        "Spike\nThe ``a`b`` helper, so do not merge yet",
        "Spike\nDon`t forget `do-not-merge`", "Spike\nHold: \\``do-not-merge``",
        "Spike\nHold: \\\\\\``do-not-merge``" ].each do |text|
        assert_not do_not_merge(text).last.success?, text
      end
    end

    should "read only the title of a Dependabot PR, whose body quotes upstream text" do
      body = "Bump rack from 3.1 to 3.2\n<details><summary>Commits</summary>\nDo not merge the old API\n</details>\n"

      log, status = do_not_merge(body, author: "dependabot[bot]")
      assert status.success?, log
      assert_not do_not_merge("[DO NOT MERGE] Bump rack\nBody.", author: "dependabot[bot]").last.success?
    end

    should "pass a PR whose body doesn't" do
      log, status = do_not_merge("Ready to merge.")

      assert status.success?, log
    end

    should "read the PR a merge group adds from the queue's branch" do
      log, status = do_not_merge("DO NOT MERGE", { "EVENT" => "merge_group", "HEAD_REF" => QUEUE_REF })

      assert_not status.success?
      assert_includes log, "PR #42's title or description"
    end

    should "fail when it cannot read the PR" do
      assert_not do_not_merge(nil).last.success?
      assert_not do_not_merge("Ready.", { "EVENT" => "merge_group", "HEAD_REF" => "refs/heads/elsewhere" }).last.success?
    end

    should "run again when the body is edited" do
      on = YAML.load_file(Rails.root.join(".github/workflows/pr-guards.yml")).then { |doc| doc.fetch(true) { doc.fetch("on") } }

      assert_includes on.dig("pull_request", "types"), "edited"
      assert_includes on.keys, "merge_group"
    end
  end

  # `gh` answers with the text the step's jq would build: author, title, then body; nil makes `gh` fail.
  def do_not_merge(text, env = {}, author: "someone")
    run_step(jobs.dig("do-not-merge", "steps").first, { "EVENT" => "pull_request", "PR_NUMBER" => "7" }.merge(env),
             gh: text && "#{author}\n#{text}")
  end

  # Runs a workflow step's script under bash as GitHub does, with `gh` printing `gh` (or failing on nil).
  def run_step(step, env, gh: nil)
    Dir.mktmpdir do |dir|
      File.write("#{dir}/answer", gh.to_s)
      File.write("#{dir}/gh", gh.nil? ? "#!/bin/sh\nexit 1\n" : "#!/bin/sh\ncat '#{dir}/answer'\n")
      File.chmod(0o755, "#{dir}/gh")
      env = { "PATH" => "#{dir}:#{ENV.fetch('PATH')}", "RUNNER_TEMP" => dir, "GITHUB_OUTPUT" => "#{dir}/output", "REPO" => "example/repo" }.merge(env)
      Open3.capture2e(env, "bash", "--noprofile", "--norc", "-e", "-c", step["run"], chdir: @repo)
    end
  end
end
