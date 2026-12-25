# frozen_string_literal: true

module RuboCop
  module Cop
    module Espalia
      # Flags a log or console line that writes what a value says rather than
      # what it is. An exception's message (also written by `"#{e}"`, `e.to_s`,
      # `format("%s", e)`, `"%s" % e` or a bare `e`), a backtrace or `inspect` output can carry a name, an
      # email, pay or a peer's raw data. Write the class and ids, and name the
      # error with `ErrorReportLog.describe(e)`: the one route by which a
      # message reaches a log line, written on one line and only while
      # config.x.log_error_messages is on.
      #
      # A console line is a logger call, or `abort`, `puts`, `print` and `warn`,
      # bare or on `$stdout`, `$stderr`, `STDOUT` or `STDERR` (which also
      # `write`), and `puts` on any variable, such as an IO handed in.
      #
      # Within a method it follows such a value into a line written later.
      #
      # What it follows:
      # - a local it was assigned to, and a collection it was appended to;
      # - an element of that collection, in a block over it;
      # - a write in a branch or a rescue that closes before the line, or
      #   later in a loop or block around it, as one that may have run;
      # - a collection of exceptions joined, or mapped through `&:message`;
      # - a hash, array or object built with the message, as a whole.
      #
      # What it doesn't follow:
      # - a value a method call returns (a call given such a value counts as
      #   carrying it);
      # - a value across methods, or through an instance variable set in
      #   another method.
      #
      # @example bad
      #   Rails.logger.warn("[slack] failed: #{e.class}: #{e.message}")
      #   abort e.message
      #   msg = e.message
      #   Rails.logger.error(msg)
      #   errors << "x: #{e.message}"
      #   errors.each { |line| io.puts line }
      #
      # @example good
      #   Rails.logger.warn("[slack] failed tenant=#{tenant.id}: #{ErrorReportLog.describe(e)}")
      #   Rails.error.report(e, handled: true, context: { tenant_id: tenant.id })
      #   abort ErrorReportLog.describe(e)
      class LogsCarryNoMessages < RuboCop::Cop::Base
        MSG =
          "Log the error class and ids, never a message, backtrace or `inspect` output. " \
          "Name an error with `ErrorReportLog.describe(e)`, or report it with " \
          "`Rails.error.report(e, handled: true, context: { ... })`."

        LEVELS = %i[debug info warn error fatal unknown add log].freeze
        CONSOLE = %i[abort puts print warn].freeze
        STREAMS = %i[$stdout $stderr].freeze
        STREAM_CONSTANTS = %i[STDOUT STDERR].freeze
        REVEALING = %i[message full_message detailed_message backtrace inspect].freeze
        # An exception written whole goes through to_s, which returns its message.
        EXCEPTION_NAMES = %i[e ex err error exception].freeze
        APPENDS = %i[<< push append unshift prepend concat].freeze
        # Calls that hand on a collection's elements, so a block over their
        # result still sees what it holds.
        KEEPS = %i[first last take drop sort uniq compact reverse select filter reject flatten to_a lazy].freeze
        # Calls whose block's first parameter is an element of the collection.
        ITERATES = %i[each each_with_index each_with_object map flat_map filter_map select filter reject find detect
                      each_slice sort_by min_by max_by sum].freeze
        # What these answer about a value never includes what it says.
        SHAPE = %i[class size length count empty? any? none? nil? present? blank?].freeze
        SCOPES = %i[def defs class module sclass].freeze
        BLOCKS = %i[block numblock itblock].freeze
        CARRIES = { exception: 1, text: 2 }.freeze
        # Code that may run without a write inside it, or run it again.
        BRANCHES = %i[if case case_match when in_pattern rescue resbody and or while until while_post until_post for
                      block numblock itblock].freeze
        LOOPS = %i[while until while_post until_post for block numblock itblock].freeze
        # Calls that write each element of a collection by what it says.
        SPILLS = %i[join to_s inspect].freeze
        MAPS = %i[map collect filter_map flat_map].freeze
        FORMATS = %i[format sprintf].freeze
        ARGUMENTS = %i[arg optarg restarg kwarg kwoptarg kwrestarg blockarg shadowarg].freeze

        # @return [void]
        def on_new_investigation
          @events = @declarations = nil
          super
        end

        # @param node [RuboCop::AST::SendNode]
        # @return [void]
        def on_send(node)
          return unless log_call?(node) || console_call?(node)

          parts = node.arguments
          parts += [ node.block_node.body ] if node.block_node&.body
          carried = carried_at(node)
          add_offense(node) if parts.any? { revealing?(it, carried) }
        end
        alias on_csend on_send

        private

        def log_call?(node)
          return false unless LEVELS.include?(node.method_name)

          receiver = node.receiver
          return false unless receiver

          name = receiver.call_type? ? receiver.method_name : (receiver.children.first if receiver.variable?)
          name.to_s.delete_prefix("@").end_with?("logger")
        end

        def console_call?(node)
          receiver = node.receiver
          return CONSOLE.include?(node.method_name) if receiver.nil? || kernel?(receiver)
          return %i[puts print write].include?(node.method_name) if stream?(receiver)

          node.method?(:puts) && receiver.variable?
        end

        def kernel?(receiver) = receiver.const_type? && top_level?(receiver) && receiver.short_name == :Kernel

        def stream?(receiver)
          (receiver.gvar_type? && STREAMS.include?(receiver.children.first)) ||
            (receiver.const_type? && top_level?(receiver) && STREAM_CONSTANTS.include?(receiver.short_name))
        end

        def top_level?(const) = const.namespace.nil? || const.namespace.cbase_type?

        def revealing?(node, carried = {})
          return false unless node.is_a?(RuboCop::AST::Node)
          return true if node.call_type? && REVEALING.include?(node.method_name)
          return true if exception?(node, carried) || text?(node, carried)

          node.each_descendant(:send, :csend).any? { REVEALING.include?(it.method_name) } ||
            node.each_descendant(:lvar, :ivar).any? do
              text?(it, carried) ||
                (exception?(it, carried) && (written_through_to_s?(it) || formatted?(it) || spilled?(it)))
            end
        end

        # An exception by its name, or a local, block parameter or collection
        # that holds one.
        def exception?(node, carried = {})
          (node.lvar_type? && EXCEPTION_NAMES.include?(node.children.first)) || carried[variable(node)] == :exception
        end

        # A local, block parameter or collection holding what a value says,
        # written as more than its shape.
        def text?(node, carried)
          return false unless carried[variable(node)] == :text

          parent = node.parent
          !(parent&.call_type? && parent.receiver.equal?(node) && SHAPE.include?(parent.method_name))
        end

        def written_through_to_s?(lvar)
          parent = lvar.parent
          return parent.parent&.dstr_type? if parent&.begin_type?

          parent&.call_type? && parent.method?(:to_s) && parent.receiver.equal?(lvar)
        end

        # An exception handed to `format`, `sprintf` or `String#%`, alone or in
        # the array or hash of values, which a `%s` writes through to_s.
        def formatted?(var)
          value = var
          value = value.parent if value.parent&.pair_type? && value.parent.value.equal?(value)
          value = value.parent if value.parent&.type?(:array, :hash)
          call = value.parent
          return false unless call&.call_type?
          return call.first_argument.equal?(value) if call.method?(:%)

          FORMATS.include?(call.method_name) && (call.receiver.nil? || kernel?(call.receiver)) &&
            call.arguments.drop(1).any? { it.equal?(value) }
        end

        # A collection of exceptions written by their messages: joined, or
        # mapped through `&:message`.
        def spilled?(var)
          call = var.parent
          return false unless call&.call_type? && call.receiver.equal?(var)
          return true if SPILLS.include?(call.method_name)

          passed = call.block_argument? && call.last_argument.children.first
          MAPS.include?(call.method_name) && passed&.sym_type? &&
            (REVEALING.include?(passed.value) || SPILLS.include?(passed.value))
        end

        # What each local, block parameter and collection the line can see
        # may hold when it runs, as { [type, name] => :exception or :text }. A write that always runs before the line replaces what came
        # earlier; one in a branch, or later in a loop around the line, adds.
        def carried_at(line)
          from = line.source_range.begin_pos
          around = line.each_ancestor.to_set { it.object_id }
          events.each_with_object({}) do |event, carried|
            next unless visible?(event, line)

            key = event[:key]
            if event[:at] < from && !event[:adds] && always?(event[:node], around)
              carried[key] = event[:kind]
            elsif event[:at] < from || looped?(event[:node], around)
              carried[key] = [ carried[key], event[:kind] ].compact.max_by { CARRIES[it] }
            end
          end.compact
        end

        def always?(node, around)
          node.each_ancestor.take_while { !around.include?(it.object_id) }.none? { BRANCHES.include?(it.type) }
        end

        def looped?(node, around)
          node.each_ancestor(*LOOPS, *SCOPES).any? { LOOPS.include?(it.type) && around.include?(it.object_id) }
        end

        def events
          @events ||= [].tap do |events|
            @events = events
            processed_source.ast&.each_node { record(it, events) }
          end
        end

        def record(node, events)
          case node.type
          when :lvasgn, :ivasgn
            value = node.children[1]
            events << event(node, node.type == :lvasgn ? :lvar : :ivar, kind(value, carried_at(node))) if value
          when :or_asgn, :op_asgn
            target = node.children.first
            carries = target.lvasgn_type? && kind(node.children.last, carried_at(node))
            events << event(target, :lvar, carries).merge(adds: true) if carries
          when :send, :csend
            appended(node, events)
          when *BLOCKS
            element(node, events)
          end
        end

        def appended(node, events)
          key = variable(node.receiver)
          return unless key && APPENDS.include?(node.method_name)

          carried = carried_at(node)
          carries = node.arguments.filter_map { kind(it, carried) }.push(carried[key]).compact.max_by { CARRIES[it] }
          events << { key:, at: node.source_range.begin_pos, kind: carries, node: } if carries
        end

        # A block over a collection that holds a message carries it into its
        # first parameter, inside that block only.
        def element(block, events)
          call = block.send_node
          return unless ITERATES.include?(call.method_name)

          root = call.receiver
          root = root.receiver while root&.call_type? && KEEPS.include?(root.method_name)
          carries = carried_at(block)[variable(root)]
          name = { numblock: :_1, itblock: :it }.fetch(block.type) { block.argument_list.first&.name }
          return unless carries && name

          events << { key: [ :lvar, name ], at: block.source_range.begin_pos, kind: carries, node: block, inside: block }
        end

        def kind(value, carried)
          if exception?(value, carried) then :exception
          elsif revealing?(value, carried) then :text
          end
        end

        def event(node, type, kind)
          { key: [ type, node.children.first ], at: node.source_range.begin_pos, kind:, node: }
        end

        # Whether the line can see the variable the write wrote: in the same
        # local scope, and inside the block the variable was declared in, as
        # a write in a nested block reaches a variable declared outside it.
        def visible?(event, line)
          return false unless scope_of(event[:node]).equal?(scope_of(line))

          home = event[:inside] || declared_in(event)
          home.nil? || line.each_ancestor(*BLOCKS).any? { it.equal?(home) }
        end

        # The innermost block holding the variable's first declaration the
        # write can see, or nil for the method or file itself.
        def declared_in(event)
          return if event[:key].first == :ivar

          seen = event[:node].each_ancestor(*BLOCKS, *SCOPES).take_while { BLOCKS.include?(it.type) }
          declaration = declarations(event[:node])[event[:key].last]&.find do |node|
            block = enclosing_block(node)
            block.nil? || seen.any? { it.equal?(block) }
          end
          declaration && enclosing_block(declaration)
        end

        def declarations(node)
          scope = scope_of(node) || processed_source.ast
          (@declarations ||= {}.compare_by_identity)[scope] ||= scope.each_node(:lvasgn, *ARGUMENTS)
            .select { scope_of(it).equal?(scope_of(node)) }
            .group_by { it.children.first }
        end

        def enclosing_block(node)
          block = node.each_ancestor(*BLOCKS, *SCOPES).first
          block if block && BLOCKS.include?(block.type)
        end

        def scope_of(node) = node.each_ancestor(*SCOPES).first

        def variable(node)
          [ node.type, node.children.first ] if node.is_a?(RuboCop::AST::Node) && (node.lvar_type? || node.ivar_type?)
        end
      end
    end
  end
end
