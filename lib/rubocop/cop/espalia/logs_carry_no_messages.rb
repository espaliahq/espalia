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
      # @example bad
      #   Rails.logger.warn("[slack] failed: #{e.class}: #{e.message}")
      #   abort e.message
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

        # @param node [RuboCop::AST::SendNode]
        # @return [void]
        def on_send(node)
          return unless log_call?(node) || console_call?(node)

          parts = node.arguments
          parts += [ node.block_node.body ] if node.block_node&.body
          add_offense(node) if parts.any? { revealing?(it) }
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

        def revealing?(node)
          return false unless node.is_a?(RuboCop::AST::Node)
          return true if node.call_type? && REVEALING.include?(node.method_name)
          return true if exception?(node)

          node.each_descendant(:send, :csend).any? { REVEALING.include?(it.method_name) } ||
            node.each_descendant(:lvar).any? { exception?(it) && written_through_to_s?(it) }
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
