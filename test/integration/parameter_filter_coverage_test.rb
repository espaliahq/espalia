# frozen_string_literal: true

require "test_helper"
require "prism"

# Every key a controller reads from params, and every free-string argument of an MCP tool, is either filtered from
# the request log or listed here as reviewed. A new key must take one side, so a name or free text can't reach the
# log by being new. A key no controller names, such as a posted field it ignores, isn't seen.
class ParameterFilterCoverageTest < ActiveSupport::TestCase
  ID_KEY = /(?:\A|_)ids?\z/
  # Marks a value the guard couldn't read, a method call or a constant it can't find. It is never covered.
  UNREAD = "unread "

  # Reviewed: ids, enums, numbers, flags, dates, settings and form wrappers whose own fields are walked separately.
  # None carries a name or text a person wrote. held_types maps type ids to new_id or leave_out. held_version and
  # confirm_held_version are a keyed hash (HrisSyncIssue#held_version) that names no one and can't be turned back into ids.
  NOT_FREE_TEXT = %w[
    activity activity_page ai_model aligned_from aligned_to all allocation applies_from approved_on archive archived
    as_level as_role assessment_cycle back base_on base_url basis before behavioural_expectation binding budget_lines by
    calibration_session calls calls_field capability capability_category card category cells challenge changes choice
    chosen clarification clear cohort_person collaborator color_scheme colour_scheme compare compare_level comparisons confirm
    confirm_count confirm_first_seen_on confirm_held_version confirm_memberships_ended confirm_units_retired copied_from
    count currency current current_returned_on current_started_on custom_domain custom_theme cycle_type dark date deficit_threshold delegation direction due_at
    effective_on effort employed enabled ends_on enrollment entity_type entry error evidence evidence_request
    evidence_type exchange_rates expires_at export_kinds external_reference facet fact feedback_exchange field fields
    fingerprint first_seen_on focus font_family frame framework framework_role_code frequency fresh from_currency
    from_level_ordinal fte funding give group held_types held_version hris_connection hris_leavings_confirmation hris_title_mapping
    illustration import_kinds inactive include_withdrawn inline inputs intent is_entry items key kind known_on layout
    leaves_on left_on level_ordinal levels light limit link_valences loaded map_scenario mapping_type mastery_threshold
    meeting_expectation_threshold migration_mappings min_group_size missing mode model month move new_ordering no_end
    notification_preferences on ordinal org_unit origin original outcome overperformance_cap page panel parts pay_bands
    period person person_action person_level perspective pins pivot place placement plan planned_end_at planning_rules
    plans position primary_cell provider rater rating reach redirect_uris reference_currency relation removed_page
    reorder retention return_to returned_on role_family roles rule scenario scenarios scheme scope scope_type settings
    settlement share shown sidebar since snapshot_every_months stage staleness_days start started_on starts_on state status step
    suggestion suggestions suggestions_enabled sync_enabled system tab target target_entity_type target_start
    team_compare team_level team_people team_ratings team_role tenant tenant_slug tenant_user theme time_zone
    to_currency top track type underperforming_threshold unit until valence version view wall_level wall_rater
    wall_valence was_top weight would_leave zoom
  ].to_set.freeze

  # Reads the keys named in params[:key], .expect, .permit, .require, .fetch, .dig, .slice and the like on params, the
  # keys in a constant or local they name, and the keys passed to a helper that reads params[key] for its caller.
  # The helpers can sit in another file, or reach params through another helper, so keys_from finds them first.
  class ParamKeys < Prism::Visitor
    READERS = %i[expect permit require fetch [] dig key? slice values_at extract_value except].freeze
    SENDERS = %i[send public_send __send__].freeze
    MUTATORS = %i[<< push append concat unshift prepend insert replace fill []=].freeze
    # A local given another value after its first, which the guard can't follow.
    CHANGED = Object.new.freeze
    # A local's first value, with the block depth it was given at, which its own local reads are counted from.
    Stored = Data.define(:value, :blocks)

    attr_reader :keys

    # @param helpers [Hash{Symbol => Set<Integer>}] each helper's name and the positions of the keys it reads
    # @param calls [Set<Array(Symbol, Symbol)>] each method that passes a helper a key, and that helper
    def initialize(helpers = {}, calls = Set.new)
      @keys = Set.new
      @helpers = helpers
      @calls = calls
      @nesting = []
      @locals = {}
      @resolving = Set.new
      @def = nil
      @blocks = 0
    end

    def visit_class_node(node) = nested(node) { super }

    def visit_module_node(node) = nested(node) { super }

    def visit_def_node(node)
      outer = [ @def, @locals, @blocks ]
      @def, @locals, @blocks = node, {}, 0
      super
    ensure
      @def, @locals, @blocks = outer
    end

    def visit_block_node(node) = scoped { super }

    def visit_lambda_node(node) = scoped { super }

    def visit_local_variable_write_node(node)
      slot = slot(node)
      @locals[slot] = @locals.key?(slot) ? CHANGED : Stored.new(node.value, @blocks)
      super
    end

    def visit_local_variable_operator_write_node(node) = changed(node) { super }

    def visit_local_variable_or_write_node(node) = changed(node) { super }

    def visit_local_variable_and_write_node(node) = changed(node) { super }

    def visit_local_variable_target_node(node) = changed(node) { super }

    def visit_call_node(node)
      arguments = node.arguments&.arguments || []
      if READERS.include?(node.name) && reads_params?(node.receiver)
        (node.name == :fetch ? arguments.first(1) : arguments).each { collect(it) }
      elsif (helper = helper_call(node, arguments))
        @calls << [ @def&.name, helper ]
        arguments = arguments.drop(1) if SENDERS.include?(node.name)
        @helpers[helper].to_a.each { collect(arguments[it]) }
      end
      changed_with_aliases(slot(node.receiver)) if node.receiver.is_a?(Prism::LocalVariableReadNode) && mutates?(node.name)
      super
    end

    private

    def nested(node)
      @nesting.push(node.constant_path.slice)
      yield
    ensure
      @nesting.pop
    end

    def scoped
      @blocks += 1
      yield
    ensure
      @locals.delete_if { |(_, level), _| level == @blocks }
      @blocks -= 1
    end

    def changed(node)
      @locals[slot(node)] = CHANGED
      yield
    end

    # A change through one name changes the array every local naming it holds, so each such local stops resolving.
    def changed_with_aliases(slot)
      pending = [ slot ]
      while (current = pending.pop)
        stored = @locals[current]
        @locals[current] = CHANGED
        pending << aliased(stored) if aliased(stored)
        @locals.each { |other, value| pending << other if aliased(value) == current }
      end
    end

    def aliased(stored)
      return unless stored.is_a?(Stored) && stored.value.is_a?(Prism::LocalVariableReadNode)

      [ stored.value.name, stored.blocks - stored.value.depth ]
    end

    # The scope a local lives in, counted in blocks from its method, so a block parameter never reads as the method's.
    def slot(node) = [ node.name, @blocks - node.depth ]

    def mutates?(name) = MUTATORS.include?(name) || name.end_with?("!")

    def helper_call(node, arguments)
      return unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)

      name = SENDERS.include?(node.name) && arguments.first.is_a?(Prism::SymbolNode) ? arguments.first.unescaped.to_sym : node.name
      name if @helpers.key?(name)
    end

    def reads_params?(receiver)
      case receiver
      when Prism::CallNode then receiver.name == :params || reads_params?(receiver.receiver)
      when Prism::ParenthesesNode then receiver.body.is_a?(Prism::StatementsNode) && reads_params?(receiver.body.body.last)
      when Prism::OrNode, Prism::AndNode then reads_params?(receiver.left) || reads_params?(receiver.right)
      when Prism::IfNode then reads_params?(receiver.statements&.body&.last) || reads_params?(receiver.subsequent)
      when Prism::ElseNode then reads_params?(receiver.statements&.body&.last)
      when Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode then %i[params @params].include?(receiver.name)
      else false
      end
    end

    def collect(node)
      case node
      when Prism::SymbolNode, Prism::StringNode then @keys << node.unescaped
      # An index into a value, as in params[:q].to_s[0, 100], names no key.
      when Prism::IntegerNode, Prism::RangeNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode then nil
      when Prism::SplatNode then collect(node.expression)
      when Prism::ConstantReadNode, Prism::ConstantPathNode then @keys.merge(constant_keys(node))
      when Prism::ArrayNode then node.elements.each { collect(it) }
      when Prism::HashNode, Prism::KeywordHashNode
        node.elements.grep(Prism::AssocNode).each do |pair|
          collect(pair.key)
          collect(pair.value)
        end
      when Prism::LocalVariableReadNode then local(node)
      else
        if node.is_a?(Prism::CallNode) && node.name == :index_with && node.block.is_a?(Prism::BlockNode)
          indexed(node)
        else
          unread(node)
        end
      end
    end

    # ROLES.index_with { SCHEMES } makes each role a wrapper of the keys the block names. With none, the roles hold the values.
    def indexed(node)
      outer, @keys = @keys, Set.new
      results(node.block.body).each { it ? collect(it) : unread(node) }
      collect(node.receiver) if @keys.empty?
    ensure
      @keys = outer.merge(@keys)
    end

    # Every value a block body can end with: its statements, each rescue clause and its else clause.
    def results(body)
      return [ body.body.last ] if body.is_a?(Prism::StatementsNode)
      return [ nil ] unless body.is_a?(Prism::BeginNode)

      clauses = [ body.statements, body.else_clause&.statements ]
      clause = body.rescue_clause
      while clause
        clauses << clause.statements
        clause = clause.subsequent
      end
      clauses.compact.map { it.body.last }
    end

    def local(node)
      slot = slot(node)
      if @locals[slot].is_a?(Stored) && @resolving.add?(slot)
        stored, blocks = @locals[slot], @blocks
        begin
          @blocks = stored.blocks
          collect(stored.value)
        ensure
          @blocks = blocks
          @resolving.delete(slot)
        end
      elsif !@locals.key?(slot) && slot.last.zero? && (position = parameter_position(node.name))
        (@helpers[@def.name] ||= Set.new) << position
      else
        unread(node)
      end
    end

    def parameter_position(name) = @def&.parameters&.requireds&.index { it.respond_to?(:name) && it.name == name }

    def unread(node) = @keys << "#{UNREAD}#{node&.slice}"

    # The keys in FIELDS, or in alias::FIELDS where alias is a local naming a constant. One that won't resolve fails the guard.
    def constant_keys(node)
      name = node.slice
      if node.is_a?(Prism::ConstantPathNode) && node.parent.is_a?(Prism::LocalVariableReadNode)
        target = @locals[slot(node.parent)].then { it.is_a?(Stored) ? it.value : it }
        return [ "#{UNREAD}#{name}" ] unless target.is_a?(Prism::ConstantReadNode) || target.is_a?(Prism::ConstantPathNode)

        name = "#{target.slice}::#{node.name}"
      end
      found = @nesting.size.downto(0).lazy.filter_map { [ *@nesting.first(it), name ].join("::").safe_constantize }.first
      found ? Array(found).flatten.map(&:to_s) : [ "#{UNREAD}#{name}" ]
    end
  end

  def filter = @filter ||= ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)

  def filtered?(key) = filter.filter(key => "x")[key] == "[FILTERED]"

  def uncovered(keys) = keys.reject { !it.start_with?(UNREAD) && (it.match?(ID_KEY) || NOT_FREE_TEXT.include?(it) || filtered?(it)) }.sort

  # A helper no caller passes a key to fails the guard, as its keys can't be read. Helpers calling only each other don't count.
  def keys_from(trees)
    helpers = {}
    loop do
      found = helpers.transform_values(&:dup)
      trees.each { it.accept(ParamKeys.new(helpers)) }
      break if helpers == found
    end
    calls = Set.new
    keys = trees.each_with_object(Set.new) { |tree, all| all.merge(ParamKeys.new(helpers, calls).tap { tree.accept(it) }.keys) }
    keys.merge((helpers.keys - reached(helpers.keys, calls).to_a).map { "#{UNREAD}#{it}" })
  end

  def reached(helpers, calls)
    found = Set.new
    pending = calls.reject { helpers.include?(it.first) }.map(&:last)
    while (helper = pending.pop)
      pending.concat(calls.select { it.first == helper }.map(&:last)) if found.add?(helper)
    end
    found
  end

  def controller_keys = keys_from(Dir[Rails.root.join("app/controllers/**/*.rb")].map { Prism.parse_file(it).value })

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

  SAMPLE_FIELDS = %i[reach display_name].freeze

  def keys_in(source) = keys_from([ Prism.parse(source).value ])

  should "read a constant passed as a key's value, and fail on a value it can't read" do
    keys = keys_in(<<~RUBY)
      class ParameterFilterCoverageTest
        def given = params.expect(entry: SAMPLE_FIELDS)
        def built = params.expect(theme: SAMPLE_FIELDS.index_with { %w[light dark] })
        def computed = params.expect(other: extra_fields)
      end
    RUBY

    assert_includes keys, "display_name"
    assert_includes keys, "dark"
    assert_includes uncovered(keys), "unread extra_fields"
  end

  should "read keys through a local, and through a helper that reads params for its caller" do
    keys = keys_in(<<~RUBY)
      class ParameterFilterCoverageTest
        def listed
          fields = %i[headline]
          params.expect(entry: fields)
        end

        def aliased
          owner = ParameterFilterCoverageTest
          params[owner::UNREAD]
        end

        def blocked
          fields = %i[block_key]
          copied = fields
          [ 1 ].each { params.permit(*copied) }
        end

        def plain(key) = params[key]
        def dated(name) = plain(name)
        def remembered = dated(:summary)
        def result = Lookup.call(params: {})[:not_a_param]
      end
    RUBY

    assert_includes keys, "headline"
    assert_includes keys, UNREAD
    assert_includes keys, "summary"
    assert_includes keys, "block_key"
    assert_not_includes keys, "not_a_param"
    assert_empty keys.select { it.start_with?(UNREAD) && it != UNREAD }
  end

  should "fail on keys it can't follow: a local that changes, a block parameter, a helper nobody calls" do
    keys = keys_in(<<~RUBY)
      class ParameterFilterCoverageTest
        def grown
          grown = %i[x]
          grown += %i[added]
          params.expect(e: grown)
        end

        def pushed
          pushed = %i[x]
          pushed << :added
          params.expect(e: pushed)
        end

        def replaced
          replaced = %i[x]
          replaced.replace(%i[added])
          params.expect(e: replaced)
        end

        def filled
          filled = %i[x]
          filled.fill(:added)
          params.expect(e: filled)
        end

        def stored
          stored = %i[x]
          stored[0] = :added
          params.expect(e: stored)
        end

        def through_copy
          through_copy = %i[x]
          copy = through_copy
          copy << :added
          params.expect(e: through_copy)
        end

        def through_original
          original = %i[x]
          through_original = original
          original << :added
          params.expect(e: through_original)
        end

        def itself
          itself = %i[x]
          itself = [ *itself, :y ]
          params.expect(e: itself)
        end

        def shadowed(key) = %i[inner].each { |key| params[key] }
        def caller = shadowed(:outer)
        def empty = params.expect(t: SAMPLE_FIELDS.index_with { [] })
        def sent = send(:plain, :through_send)
        def selfed = self.plain(:through_self)
        def plain(key) = params[key]
        def unused(key) = params[key]
        def lonely(key, other) = params[key] || lonely(other, key)
        def ping(key) = params[key] || pong(key)
        def pong(key) = ping(key)
      end
    RUBY

    assert_equal [ "unread filled", "unread grown", "unread itself", "unread key", "unread lonely", "unread ping", "unread pong", "unread pushed", "unread replaced", "unread stored", "unread through_copy", "unread through_original", "unread unused" ], uncovered(keys).grep(/\A#{UNREAD}/o)
    assert_includes keys, "display_name"
    assert_includes keys, "through_send"
    assert_includes keys, "through_self"
    assert_not_includes keys, "outer"
  end

  should "read every key a helper takes, one that calls itself too, behind a wrapped params, and in a block that rescues" do
    keys = keys_in(<<~RUBY)
      class ParameterFilterCoverageTest
        def nested(scope, key) = params.dig(scope, key)
        def profile = nested(:scope_key, :inner_key)
        def swapped(key, other) = params[key] || swapped(other, key)
        def recursed = swapped(:first_key, :second_key)
        def wrapped = (params[:filters] || {}).fetch(:wrapped_key)
        def held = @params.fetch(:held_key)
        def rescued
          fields = SAMPLE_FIELDS.index_with do
            %i[rescued_key]
          rescue KeyError
            []
          end
          params.expect(t: fields)
        end

        def recovered
          fields = SAMPLE_FIELDS.index_with do
            raise KeyError
            %i[tried_key]
          rescue ArgumentError
            %i[first_rescue_key]
          rescue KeyError
            %i[second_rescue_key]
          else
            %i[else_value_key]
          end
          params.expect(t: fields)
        end
      end
    RUBY

    assert_empty %w[scope_key inner_key first_key second_key wrapped_key held_key rescued_key first_rescue_key second_rescue_key else_value_key] - keys.to_a
  end

  should "read params on either side of a choice, and pass an index into a value" do
    keys = keys_in(<<~RUBY)
      class ParameterFilterCoverageTest
        def either = (@filters || params).fetch(:right_key)
        def chosen = (ready? ? params : {}).fetch(:then_key)
        def chained = (if a? then {} elsif b? then {} else params end).fetch(:else_key)
        def middle = (if a? then {} elsif b? then params else {} end).fetch(:elsif_key)
        def cut = params[:q].to_s[0, 100]
      end
    RUBY

    assert_empty %w[right_key then_key else_key elsif_key q] - keys.to_a
    assert_empty keys.select { it.start_with?(UNREAD) }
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
