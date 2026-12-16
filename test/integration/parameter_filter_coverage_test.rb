# frozen_string_literal: true

require "test_helper"
require "prism"

# Every key a controller reads from params, and every free-string argument of an MCP tool, is either filtered from
# the request log or listed here as reviewed. A new key must take one side, so a name or free text can't reach the
# log by being new. A key no controller names, such as a posted field it ignores, isn't seen.
class ParameterFilterCoverageTest < ActiveSupport::TestCase
  ID_KEY = /(?:\A|_)ids?\z/

  # Reviewed: ids, enums, numbers, flags, dates, settings and form wrappers whose own fields are walked separately.
  # None carries a name or text a person wrote.
  NOT_FREE_TEXT = %w[
    activity ai_model aligned_from aligned_to allocation applies_from approved_on archive archived as_level as_role
    assessment_cycle back base_on base_url basis before behavioural_expectation binding budget_lines by
    calibration_session calls calls_field capability capability_category card category cells challenge changes choice
    clarification clear cohort_person collaborator color_scheme colour_scheme compare compare_level comparisons
    confirm confirm_count confirm_first_seen_on confirm_memberships_ended confirm_units_retired copied_from count currency
    current custom_domain custom_theme cycle_type dark date deficit_threshold delegation direction due_at effective_on
    effort enabled ends_on enrollment entity_type entry error evidence evidence_request evidence_type exchange_rates
    expires_at export_kinds external_reference facet fact feedback_exchange field fields fingerprint focus font_family
    frame framework framework_role_code frequency fresh from_currency from_level_ordinal fte funding group hris_connection
    hris_leavings_confirmation hris_title_mapping illustration import_kinds include_withdrawn inline inputs intent is_entry items key kind
    known_on layout leaves_on level_ordinal levels light limit link_valences loaded mapping_type
    mastery_threshold meeting_expectation_threshold migration_mappings min_group_size mode model month move
    new_ordering no_end notification_preferences ordinal org_unit original outcome overperformance_cap page parts
    pay_bands person person_action person_level perspective pins pivot place placement plan planned_end_at
    planning_rules plans position primary_cell provider rater rating reach redirect_uris reference_currency relation
    reorder retention return_to role_family roles rule scenario scenarios scheme scope scope_type settings settlement
    share since snapshot_every_months stage staleness_days start starts_on state status suggestion suggestions
    suggestions_enabled system tab target target_entity_type target_start team_compare team_level team_people
    team_ratings team_role tenant tenant_slug tenant_user theme time_zone to_currency top track type
    underperforming_threshold until valence version view wall_level wall_rater wall_valence was_top weight zoom
  ].to_set.freeze

  # Reads the keys named in params[:key], .expect, .permit, .require, .fetch, .dig, .slice and the like on anything named params,
  # and the keys in a constant they splat.
  class ParamKeys < Prism::Visitor
    READERS = %i[expect permit require fetch [] dig key? slice values_at extract_value except].freeze

    attr_reader :keys

    def initialize
      @keys = Set.new
      @nesting = []
    end

    def visit_class_node(node) = nested(node) { super }

    def visit_module_node(node) = nested(node) { super }

    def visit_call_node(node)
      if READERS.include?(node.name) && node.receiver&.slice&.match?(/\bparams\b/)
        arguments = node.arguments&.arguments || []
        (node.name == :fetch ? arguments.first(1) : arguments).each { collect(it) }
      end
      super
    end

    private

    def nested(node)
      @nesting.push(node.constant_path.slice)
      yield
    ensure
      @nesting.pop
    end

    def collect(node)
      case node
      when Prism::SymbolNode, Prism::StringNode then @keys << node.unescaped
      when Prism::SplatNode then @keys.merge(splatted(node.expression))
      when Prism::ArrayNode then node.elements.each { collect(it) }
      when Prism::HashNode, Prism::KeywordHashNode
        node.elements.grep(Prism::AssocNode).each do |pair|
          collect(pair.key)
          collect(pair.value)
        end
      end
    end

    # The keys in permit(*FIELDS). One that won't resolve is kept by name, so the guard fails on it.
    def splatted(node)
      return [] unless node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

      found = @nesting.size.downto(0).lazy.filter_map { [ *@nesting.first(it), node.slice ].join("::").safe_constantize }.first
      found ? Array(found).flatten.map(&:to_s) : [ "*#{node.slice}" ]
    end
  end

  def filter = @filter ||= ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)

  def filtered?(key) = filter.filter(key => "x")[key] == "[FILTERED]"

  def uncovered(keys) = keys.reject { it.match?(ID_KEY) || NOT_FREE_TEXT.include?(it) || filtered?(it) }.sort

  def controller_keys
    Dir[Rails.root.join("app/controllers/**/*.rb")].each_with_object(Set.new) do |file, keys|
      keys.merge(ParamKeys.new.tap { Prism.parse_file(file).value.accept(it) }.keys)
    end
  end

  def free_strings(properties, found = Set.new)
    (properties || {}).each do |key, schema|
      types = Array(schema["type"])
      items = schema["items"] || {}
      if types.include?("object") && schema["properties"].blank? then found << key
      elsif types.include?("object") then free_strings(schema["properties"], found)
      elsif types.include?("array") && items["type"] == "object" then free_strings(items["properties"], found)
      elsif (types.include?("string") || items["type"] == "string") && !schema["enum"] && !items["enum"] && schema["format"] != "uuid"
        found << key
      end
    end
    found
  end

  def tool_keys
    Dir[Rails.root.join("test/mcp/tool_snapshots/*.json")].each_with_object(Set.new) do |file, keys|
      keys.merge(free_strings(JSON.parse(File.read(file)).dig("inputSchema", "properties")))
    end
  end

  should "filter or review every key a controller reads from params" do
    assert_empty uncovered(controller_keys),
                 "Filter these in config/initializers/filter_parameter_logging.rb, or add them to NOT_FREE_TEXT if they hold no name or text"
  end

  should "filter or review every free-string argument of an MCP tool" do
    assert_empty uncovered(tool_keys),
                 "Filter these in config/initializers/filter_parameter_logging.rb, or add them to NOT_FREE_TEXT if they hold no name or text"
  end

  should "find the keys it guards, inside wrappers and free-form objects too" do
    assert_includes controller_keys, "comment"
    assert_includes controller_keys, "names"
    assert_includes controller_keys, "fte"
    assert_includes tool_keys, "body"
    assert_includes tool_keys, "metadata"
    assert_operator controller_keys.size, :>, 200
  end
end
