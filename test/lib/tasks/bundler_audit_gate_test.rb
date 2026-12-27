# frozen_string_literal: true

require "test_helper"
require Rails.root.join("lib/tasks/bundler_audit_gate").to_s

class BundlerAuditGateTest < ActiveSupport::TestCase
  GemStub = Struct.new(:name, :version)
  SpecStub = Struct.new(:name)

  class DefinitionStub
    attr_reader :asked_for

    def initialize(shipped:, all:)
      @shipped = shipped
      @all = all
    end

    def groups = %i[default production development test]

    def specs_for(groups)
      @asked_for = groups
      @shipped.map { |name| SpecStub.new(name) }
    end

    def specs = @all.map { |name| SpecStub.new(name) }
  end

  def advisory(id: "CVE-2099-0001", patched: [ ">= 2.0" ])
    Bundler::Audit::Advisory.new(nil, id, "https://example.test/#{id}", "A test advisory", nil, nil, nil, 5.3, id.delete_prefix("CVE-"), nil, nil, [],
                                 patched.map { |requirement| Gem::Requirement.new(requirement) })
  end

  def unpatched(name, advisory = self.advisory)
    Bundler::Audit::Results::UnpatchedGem.new(GemStub.new(name, Gem::Version.new("1.0")), advisory)
  end

  def run_gate(results, unshipped: Set["lookbook_only"], annotate: false)
    out = StringIO.new
    status = BundlerAuditGate.new(results:, unshipped:, out:, annotate:).call
    [ status, out.string ]
  end

  context "classifying findings" do
    should "warn and pass on an advisory for a gem the image leaves out" do
      status, output = run_gate([ unpatched("lookbook_only") ])

      assert_equal 0, status
      assert_match(/^WARN .*lookbook_only 1\.0: CVE-2099-0001/, output)
      assert_equal "bundler-audit: 0 failing (shipped), 1 warning (not shipped)", output.lines.last.chomp
    end

    should "fail on an advisory for a production gem, at any severity" do
      low = advisory.tap { |a| a.cvss_v3 = 0.1 }
      status, output = run_gate([ unpatched("rails", low), unpatched("lookbook_only") ])

      assert_equal 1, status
      assert_match(/^FAIL: rails 1\.0/, output)
      assert_equal "bundler-audit: 1 failing (shipped), 1 warning (not shipped)", output.lines.last.chomp
    end

    should "fail on an insecure gem source" do
      status, output = run_gate([ Bundler::Audit::Results::InsecureSource.new("http://gems.example.test/") ])

      assert_equal 1, status
      assert_match %r{^FAIL: insecure gem source http://gems\.example\.test/}, output
    end

    should "annotate under GitHub Actions and keep the tally last" do
      _status, output = run_gate([ unpatched("rails"), unpatched("lookbook_only") ], annotate: true)

      assert_includes output, "::error title=bundler-audit error::rails 1.0: CVE-2099-0001 A test advisory"
      assert_includes output, "::warning title=bundler-audit warning::lookbook_only 1.0: CVE-2099-0001 A test advisory"
      assert_match(/\Abundler-audit: 1 failing/, output.lines.last)
    end

    should "keep an advisory's title to one line, so it cannot start a workflow command" do
      hostile = advisory.tap { |a| a.title = "Bad\n::set-output name=x::y\r\nmore" }
      _status, output = run_gate([ unpatched("rails", hostile) ], annotate: true)

      assert_includes output, "::error title=bundler-audit error::rails 1.0: CVE-2099-0001 Bad ::set-output name=x::y more\n"
      assert_empty output.lines.grep(/\A::set-output/)
    end

    should "say when an advisory has no patched release" do
      _status, output = run_gate([ unpatched("rails", advisory(patched: [])) ])

      assert_includes output, "Solution: no patched release yet"
    end

    should "report a clean lockfile as before" do
      assert_equal [ 0, "No vulnerabilities found\n" ], run_gate([])
    end
  end

  context "placing gems" do
    should "count a gem a production gem depends on as production, whatever its Gemfile group" do
      definition = DefinitionStub.new(shipped: %w[rails nokogiri], all: %w[rails nokogiri lookbook css_parser])

      assert_equal Set["lookbook", "css_parser"], BundlerAuditGate.unshipped_gems(definition)
    end

    should "treat an unplaceable gem as production" do
      definition = DefinitionStub.new(shipped: %w[rails], all: %w[rails lookbook])
      status, = run_gate([ unpatched("other_platform_gem") ], unshipped: BundlerAuditGate.unshipped_gems(definition))

      assert_equal 1, status
    end

    should "count every gem as production when the groups cannot be read" do
      broken = Object.new
      def broken.groups = %i[default production development test]
      def broken.specs_for(_groups) = raise(Bundler::GemNotFound, "boom")
      out = StringIO.new

      assert_empty BundlerAuditGate.unshipped_gems(broken, out:)
      assert_match(/Could not read the gem groups \(Bundler::GemNotFound\); every advisory counts as production/, out.string)
    end

    should "count the test group as unshipped, since the image leaves it out" do
      definition = DefinitionStub.new(shipped: %w[rails], all: %w[rails capybara lookbook])

      assert_equal Set["capybara", "lookbook"], BundlerAuditGate.unshipped_gems(definition)
      assert_equal %i[default production], definition.asked_for
    end

    should "leave out of every production build exactly the groups the gate warns on" do
      dockerfile = Rails.root.join("Dockerfile").read[/BUNDLE_WITHOUT="([^"]*)"/, 1]
      build_script = Rails.root.join("bin/render-build").read[/^bundle config set --local without "([^"]*)"$/, 1]

      { "Dockerfile" => dockerfile, "bin/render-build" => build_script }.each do |file, groups|
        assert groups, "#{file} names no groups to leave out"
        assert_equal BundlerAuditGate::UNSHIPPED_GROUPS, groups.split(/[:\s]+/).map(&:to_sym), file
      end
    end

    should "place today's lockfile: css_parser and capybara stay out; phlex and rails ship" do
      unshipped = BundlerAuditGate.unshipped_gems(Bundler.definition, out: StringIO.new)

      assert_includes unshipped, "css_parser"
      assert_not_includes unshipped, "phlex"
      assert_not_includes unshipped, "rails"
      assert_includes unshipped, "capybara"
    end
  end

  context "running the check" do
    setup do
      @dir = Dir.mktmpdir
      FileUtils.mkdir_p(File.join(@dir, "db/gems/leaky"))
      File.write(File.join(@dir, "db/gems/leaky/CVE-2099-0002.yml"), <<~YAML)
        gem: leaky
        cve: 2099-0002
        url: https://example.test/CVE-2099-0002
        title: Leaky leaks
        date: 2099-01-01
        description: Test advisory.
        patched_versions:
          - ">= 2.0"
      YAML
      File.write(File.join(@dir, "Gemfile.lock"), <<~LOCK)
        GEM
          remote: https://rubygems.org/
          specs:
            leaky (1.0)

        PLATFORMS
          ruby

        DEPENDENCIES
          leaky
      LOCK
    end

    teardown { FileUtils.remove_entry(@dir) }

    should "still honour the ignore list" do
      File.write(File.join(@dir, "audit.yml"), "ignore:\n  - CVE-2099-0002\n")
      database = Bundler::Audit::Database.new(File.join(@dir, "db"))

      assert_empty Bundler::Audit::Scanner.new(@dir, "Gemfile.lock", database, "audit.yml").scan.to_a
      assert_equal 1, Bundler::Audit::Scanner.new(@dir, "Gemfile.lock", database, "none.yml").scan.to_a.size
    end

    should "scan without updating when the advisory database is not a git checkout" do
      out = StringIO.new
      database = Bundler::Audit::Database.new(File.join(@dir, "db"))

      Bundler::Audit::Database.stub(:exists?, true) do
        Bundler::Audit::Database.stub(:new, database) do
          assert_same database, BundlerAuditGate.database(update: true, out:)
        end
      end
      assert_match(/Skipping update/, out.string)
    end

    should "fail when the advisory database cannot be updated" do
      out = StringIO.new
      failing = Object.new
      def failing.update!(**) = raise(Bundler::Audit::Database::UpdateFailed, "pull failed")

      Bundler::Audit::Database.stub(:exists?, true) do
        Bundler::Audit::Database.stub(:new, failing) do
          assert_equal 1, BundlerAuditGate.run(%w[--update], out:)
        end
      end
      assert_match(/could not finish: Bundler::Audit::Database::UpdateFailed/, out.string)
    end

    should "refuse arguments it does not understand, rather than ignore them" do
      out = StringIO.new

      assert_equal 1, BundlerAuditGate.run(%w[--ignore CVE-2099-0002], out:)
      assert_match(/accepts only --update/, out.string)
    end
  end
end
