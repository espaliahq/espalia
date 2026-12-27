# frozen_string_literal: true

require "set"
require "bundler/audit/database"
require "bundler/audit/scanner"

# Checks Gemfile.lock against the Ruby advisory database for bin/bundler-audit.
#
# An advisory on a gem that only the development and test groups bring in is a
# warning; any other advisory, and any insecure gem source, fails the check.
# Lives under lib/tasks, which production never loads, because it reaches into
# bundler-audit, a development gem.
class BundlerAuditGate
  CONFIG_FILE = "config/bundler-audit.yml"
  # The groups the Dockerfile and bin/render-build leave out; every other group ships.
  UNSHIPPED_GROUPS = %i[development test].freeze

  # Runs the check the way CI and precommit call it.
  #
  # @param args [Array<String>] the arguments after `check`; only `--update` is accepted
  # @param out [IO] where the report goes
  # @return [Integer] the exit status: 0 when nothing fails, else 1
  def self.run(args, out: $stdout)
    unknown = args - [ "--update" ]
    if unknown.any?
      out.puts "bin/bundler-audit check accepts only --update, got #{unknown.join(' ')}"
      return 1
    end

    results = Bundler::Audit::Scanner.new(Dir.pwd, "Gemfile.lock", database(update: args.include?("--update"), out:), CONFIG_FILE).scan.to_a
    new(results:, unshipped: unshipped_gems(out:), out:, annotate: ENV["GITHUB_ACTIONS"] == "true").call
  rescue StandardError => e
    out.puts "bundler-audit could not finish: #{e.class}"
    1
  end

  # @param update [Boolean] whether to refresh a database that is already downloaded
  # @param out [IO] where to say an update was skipped
  # @return [Bundler::Audit::Database]
  def self.database(update:, out: $stdout)
    if !Bundler::Audit::Database.exists?
      Bundler::Audit::Database.download(quiet: true)
    elsif update && Bundler::Audit::Database.new.update!(quiet: true).nil?
      out.puts "Skipping update, the advisory database is not a git checkout"
    end
    Bundler::Audit::Database.new
  end

  # The gems only the unshipped groups bring in, read from the resolved
  # graph: a gem that a shipped gem depends on is never in this set, whichever
  # group the Gemfile lists it under.
  #
  # @param definition [Bundler::Definition]
  # @param out [IO] where to say so if the graph cannot be read
  # @return [Set<String>] gem names; empty if the graph cannot be read, so every advisory fails
  def self.unshipped_gems(definition = Bundler.definition, out: $stdout)
    shipped = definition.specs_for(definition.groups - UNSHIPPED_GROUPS).map(&:name).to_set
    definition.specs.map(&:name).to_set - shipped
  rescue StandardError => e
    out.puts "Could not read the gem groups (#{e.class}); every advisory counts as production."
    Set.new
  end

  # @param results [Array<Bundler::Audit::Results::UnpatchedGem, Bundler::Audit::Results::InsecureSource>]
  # @param unshipped [Set<String>] gem names whose advisories only warn
  # @param out [IO]
  # @param annotate [Boolean] whether to add GitHub Actions annotations
  def initialize(results:, unshipped:, out:, annotate:)
    @results = results
    @unshipped = unshipped
    @out = out
    @annotate = annotate
  end

  # Prints every finding, then the tally as the last line.
  #
  # @return [Integer] 0 when every finding is a warning, else 1
  def call
    warnings, failures = @results.partition { |result| warning?(result) }
    failures.each { |result| report(result, "FAIL", "error") }
    warnings.each { |result| report(result, "WARN (not shipped, bump it)", "warning") }
    @out.puts tally(failures.size, warnings.size)
    failures.empty? ? 0 : 1
  end

  private

  def warning?(result)
    result.is_a?(Bundler::Audit::Results::UnpatchedGem) && @unshipped.include?(result.gem.name)
  end

  def report(result, label, level)
    summary = summarise(result)
    @out.puts "#{label}: #{summary}"
    details(result).each { |line| @out.puts "  #{line}" }
    @out.puts "::#{level} title=bundler-audit #{level}::#{summary}" if @annotate
  end

  def summarise(result)
    return "insecure gem source #{result.source}" unless result.is_a?(Bundler::Audit::Results::UnpatchedGem)

    advisory = result.advisory
    one_line("#{result.gem.name} #{result.gem.version}: #{advisory.identifiers.join(', ')} #{advisory.title}")
  end

  # Advisory text comes from outside the repo; a line break in it could start a workflow command of its own.
  def one_line(text) = text.gsub(/\s+/, " ").strip

  def details(result)
    return [] unless result.is_a?(Bundler::Audit::Results::UnpatchedGem)

    advisory = result.advisory
    solution = advisory.patched_versions.empty? ? "no patched release yet" : "update to #{advisory.patched_versions.join(' or ')}"
    [ "Criticality: #{advisory.criticality || 'unknown'}", "URL: #{one_line(advisory.url.to_s)}", "Solution: #{solution}" ]
  end

  def tally(failing, warning)
    return "No vulnerabilities found" if failing.zero? && warning.zero?

    "bundler-audit: #{failing} failing (shipped), #{warning} warning (not shipped)"
  end
end
