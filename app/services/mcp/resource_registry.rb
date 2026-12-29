# frozen_string_literal: true

# MCP resources surface — addressable read-only entities the LLM can pin
# to context once and reference repeatedly. Complements the tool surface
# (which is action-shaped) with stable URIs that resolve to the same
# JSON payloads the corresponding tools return:
#
#   framework://<framework_id>   → Operations::Frameworks::Get
#   assessment://<assignment_id> → Operations::Assessments::Get
#
# `list` enumerates the resources the calling context can see (subject
# to acts_as_tenant + Pundit), a page at a time: frameworks by name, then
# assessments oldest first. `read` parses the URI and dispatches to
# the underlying Operation — so a resource is exactly the tool's payload,
# no schema duplication. Pundit denial inside an Operation maps to
# JSON-RPC -32603 by the request handler.
class Mcp::ResourceRegistry
  FRAMEWORK_PREFIX  = "framework://"
  ASSESSMENT_PREFIX = "assessment://"
  private_constant :FRAMEWORK_PREFIX, :ASSESSMENT_PREFIX

  # Resources a page holds.
  PAGE_SIZE = 100

  class << self
    # @return [Integer] resources a page holds; a seam for tests
    def page_size = PAGE_SIZE

    # @param context [AuthorizationContext]
    # @param cursor [String, nil] a previous page's nextCursor
    # @return [Hash] `{ resources: [...] }`, with `nextCursor:` while more remain
    # @raise [Operations::Base::ParameterError] for a cursor this list did not give out
    def list(context:, cursor: nil)
      position = Operations::KeysetCursor.decode(cursor, sections: { "framework" => 2, "assessment" => 2 })
      size = page_size
      rows = []
      rows.concat(frameworks(context, after: position&.key, limit: size + 1)) if position.nil? || position.section == "framework"
      if rows.size <= size
        after = position&.key if position&.section == "assessment"
        rows.concat(assessments(context, after:, limit: size + 1 - rows.size))
      end

      page = rows.first(size)
      result = { resources: page.map(&:first) }
      result[:nextCursor] = Operations::KeysetCursor.encode(*page.last.last) if rows.size > size
      result
    end

    # @param uri [String]
    # @param context [AuthorizationContext]
    # @return [Hash] same payload as the matching Operation
    # @raise [Mcp::RequestHandler::MethodNotFound] for unrecognised URI shapes
    def read(uri:, context:)
      case uri
      when /\A#{Regexp.escape(FRAMEWORK_PREFIX)}(?<id>[^?#]+)/o
        Operations::Frameworks::Get.call(context: context, params: { framework_id: Regexp.last_match[:id] })
      when /\A#{Regexp.escape(ASSESSMENT_PREFIX)}(?<id>[^?#]+)/o
        Operations::Assessments::Get.call(context: context, params: { assignment_id: Regexp.last_match[:id] })
      else
        raise Mcp::RequestHandler::MethodNotFound, "unknown resource uri: #{uri}"
      end
    end

    private

    # @return [Array<Array(Hash, Array)>] each descriptor with its cursor position
    def frameworks(context, after:, limit:)
      # Mirror Operations::Frameworks::List authorization so the resource
      # surface can't be a Pundit bypass for the equivalent tool.
      return [] unless FrameworkPolicy.new(context, FrameworkState::Framework).index?

      scope = FrameworkState::Framework.order(:name, :framework_id)
      scope = scope.where("(framework_states.name, framework_states.framework_id) > (?, ?)", *after) if after
      scope.limit(limit).map do |fw|
        descriptor = {
          uri: "#{FRAMEWORK_PREFIX}#{fw.framework_id}",
          name: fw.name,
          description: "Framework v#{fw.current_published_version}",
          mimeType: "application/json"
        }
        [ descriptor, [ "framework", [ fw.name, fw.framework_id ] ] ]
      end
    end

    # The caller's own assessments and those of everyone below them in the
    # line, read afresh on every page.
    #
    # @return [Array<Array(Hash, Array)>] each descriptor with its cursor position
    def assessments(context, after:, limit:)
      return [] if context.person.nil? || limit <= 0

      scope = PersonFrameworkAssignment
        .where(person_id: [ context.person.id, *context.person.line_below.pluck(:id) ])
        .includes(:framework).order(:created_at, :id)
      if after
        at = Operations::KeysetCursor.parse_time(after.first)
        scope = scope.where("(person_framework_assignments.created_at, person_framework_assignments.id) > (?, ?)", at, after.last)
      end
      assignments = scope.limit(limit).to_a
      report_person_ids = assignments.map(&:person_id).uniq - [ context.person.id ]
      report_people = report_person_ids.empty? ? {} : Person.where(id: report_person_ids).index_by(&:id)

      assignments.map do |a|
        descriptor = {
          uri: "#{ASSESSMENT_PREFIX}#{a.id}",
          name: assessment_name(a, context, report_people),
          description: "Assessment on #{a.framework&.name}",
          mimeType: "application/json"
        }
        [ descriptor, [ "assessment", [ Operations::KeysetCursor.time_key(a.created_at), a.id ] ] ]
      end
    end

    def assessment_name(assignment, context, report_people)
      if assignment.person_id == context.person.id
        "My assessment — #{assignment.framework&.name}"
      else
        person = report_people[assignment.person_id]
        "#{person&.name || 'Report'} — #{assignment.framework&.name}"
      end
    end
  end
end
