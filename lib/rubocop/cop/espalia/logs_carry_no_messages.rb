# frozen_string_literal: true

module RuboCop
  module Cop
    module Espalia
      # Flags a log or console line that writes what a value says rather than
      # what it is. An exception's message (also written by `"#{e}"`, `e.to_s`
      # or a bare `e`), a backtrace or `inspect` output can carry a name, an
      # email, pay or a peer's raw data. Write the class and ids, and name the
      # error with `ErrorReportLog.describe(e)`: the one route by which a
      # message reaches a log line, written on one line and only while
      # config.x.log_error_messages is on.
      #
      # A console line is a logger call, or `abort`, `puts`, `print` and `warn`,
      # bare or on `$stdout`, `$stderr`, `STDOUT` or `STDERR` (which also
      # `write`), and `puts` on any variable, such as an IO handed in.
      #
      # Within a method it follows such a value through a local it was
      # assigned to, and through a collection it was appended to, into a line
      # written later.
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
        # What these answer about a value never includes what it says.
        SHAPE = %i[class size length count empty? any? none? nil? present? blank?].freeze

        # @return [void]
        def on_new_investigation
          @carried = nil
          super
        end

        # @param node [RuboCop::AST::SendNode]
        # @return [void]
        def on_send(node)
          return unless log_call?(node) || console_call?(node)

          parts = node.arguments
          parts += [ node.block_node.body ] if node.block_node&.body
          carried = carried_before(node)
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
          return true if exception?(node) || carried_whole?(node, carried)

          node.each_descendant(:send, :csend).any? { REVEALING.include?(it.method_name) } ||
            node.each_descendant(:lvar).any? { exception?(it) && written_through_to_s?(it) } ||
            node.each_descendant(:lvar, :ivar).any? { carried_whole?(it, carried) }
        end

        def carried_whole?(node, carried)
          return false unless carried.key?(variable(node))

          parent = node.parent
          !(parent&.call_type? && parent.receiver.equal?(node) && SHAPE.include?(parent.method_name))
        end

        # The locals and collections in the line's method that carry a
        # revealing value by the time the line runs, as [type, name] pairs.
        def carried_before(node)
          scope = node.each_ancestor(:def, :defs).first || node.each_ancestor.to_a.last || node
          before(carried_in(scope), node)
        end

        def before(carried, node) = carried.select { |_, from| from < node.source_range.begin_pos }

        def carried_in(scope)
          @carried ||= {}.compare_by_identity
          @carried[scope] ||= begin
            carried = {}
            loop do
              known = carried.size
              own_nodes(scope).each { carry(it, carried) }
              break if carried.size == known
            end
            carried
          end
        end

        def own_nodes(scope)
          scope.each_descendant(:lvasgn, :or_asgn, :op_asgn, :send, :csend, :block, :numblock, :itblock).select do |it|
            it.each_ancestor(:def, :defs).first.equal?(scope.def_type? || scope.defs_type? ? scope : nil)
          end
        end

        def carry(node, carried)
          earlier = before(carried, node)
          case node.type
          when :lvasgn
            value = node.children[1]
            note(carried, [ :lvar, node.children.first ], node) if value && revealing?(value, earlier)
          when :or_asgn, :op_asgn
            target, *, value = *node
            note(carried, [ :lvar, target.children.first ], node) if target.lvasgn_type? && revealing?(value, earlier)
          when :send, :csend
            receiver = node.receiver
            if APPENDS.include?(node.method_name) && variable(receiver) && node.arguments.any? { revealing?(it, earlier) }
              note(carried, variable(receiver), node)
            end
          else
            root = node.send_node
            root = root.receiver while root&.call_type?
            return unless root && earlier.key?(variable(root))

            node.argument_list.each { note(carried, [ :lvar, it.name ], node) } if node.block_type?
            note(carried, [ :lvar, node.numblock_type? ? :_1 : :it ], node) unless node.block_type?
          end
        end

        def variable(node)
          [ node.type, node.children.first ] if node.is_a?(RuboCop::AST::Node) && (node.lvar_type? || node.ivar_type?)
        end

        def note(carried, key, node)
          from = node.source_range.begin_pos
          carried[key] = from unless carried[key] && carried[key] <= from
        end

        def exception?(node)
          node.lvar_type? && EXCEPTION_NAMES.include?(node.children.first)
        end

        def written_through_to_s?(lvar)
          parent = lvar.parent
          return parent.parent&.dstr_type? if parent&.begin_type?

          parent&.call_type? && parent.method?(:to_s) && parent.receiver.equal?(lvar)
        end
      end
    end
  end
end
