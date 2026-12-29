# frozen_string_literal: true

require "test_helper"

# An aggregate or command handler refuses with DomainRefusal, so the reason
# reaches an MCP client as -32602. A bare `raise "..."` would reach it as an
# internal error.
class DomainRefusalTest < ActiveSupport::TestCase
  BARE_RAISE = /\b(?:raise|fail)\b\s*\(?\s*["']/

  # Not converted yet. org_graph waits for two changes editing its aggregate.
  NOT_YET = %w[org_graph person_development assessment_cycles].map { %r{\Aapp/contexts/#{it}/} }.freeze

  should "find no bare string raise in an aggregate or command handler" do
    files = Rails.root.glob("app/contexts/**/*{aggregate,command_handler}.rb")
                 .map { it.relative_path_from(Rails.root).to_s }
                 .reject { |path| NOT_YET.any? { path.match?(it) } }
    assert files.any?

    bare = files.flat_map do |path|
      File.foreach(Rails.root.join(path)).with_index(1).filter_map { |line, number| "#{path}:#{number}" if line.match?(BARE_RAISE) }
    end
    assert_empty bare, "raise DomainRefusal, \"...\" instead"
  end
end
