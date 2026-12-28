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
      # - a local it was assigned to, by `=`, `||=`, `&&=`, `+=` or `a, b =`,
      #   and a collection it was appended or stored to;
      # - an element of that collection, in a block over it or read through
      #   `first`, `last` and the other calls that hand elements on;
      # - a write in a branch or a rescue, or later in a loop around the line,
      #   as one that may have run; a block that runs once, such as a rake
      #   `task` or `transaction`, is no loop;
      # - a write after a callback, lambda or thread block the line sits in,
      #   as the block may run later;
      # - a collection of exceptions, built or appended to, joined or mapped
      #   through `&:message`;
      # - an array or hash built with the message, as a whole, and each field
      #   of a hash built with literal keys, by its own value;
      # - the fields a write or a merge of literal keys names, on a local or
      #   on each element of a collection, apart from its other fields;
      # - a hash's keys apart from its values, in a block over its pairs.
      #
      # It follows a field merged or mapped through another, and a field
      # written over, apart only for a local whose every write it sees in the
      # method; for any other, the whole local.
      #
      # What it doesn't follow:
      # - a value a method call returns (a call given such a value counts as
      #   carrying it);
      # - a value across methods, or through an instance variable set in
      #   another method.
      #
      # A local named like an exception counts as one, unless it was last
      # assigned a string or what `ErrorReportLog` writes.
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
        APPENDS = %i[<< push append unshift prepend concat insert].freeze
        # Writes to a hash's fields, followed only on a hash built as a literal.
        STORES = %i[[]= store merge! update].freeze
        # Merges whose keys join what a field held: one recurses into it, the
        # other keeps it.
        KEYED_MERGES = %i[deep_merge! reverse_merge!].freeze
        # Calls that hand on a collection's elements, so a block over their
        # result still sees what it holds.
        KEEPS = %i[first last take drop sort uniq compact reverse select filter reject flatten to_a lazy find detect
                   sample min_by max_by sort_by find_all take_while drop_while].freeze
        # Calls that return the same objects a collection holds, so a change
        # to what they return changes the collection.
        ELEMENTS = %i[first last find detect sample min_by max_by].freeze
        # Calls that hand on a hash's pairs as a collection of pairs.
        PAIR_KEEPS = %i[select filter reject find_all sort sort_by to_a take drop take_while drop_while reverse uniq
                        compact lazy].freeze
        # The element calls that hand on a hash's pairs as a sorted or cut list.
        SORTS_PAIRS = %i[sort_by find_all take_while drop_while].freeze
        # Calls that hand on one element, or as many as a count asks for.
        COUNTED = %i[first last sample min_by max_by].freeze
        # Calls whose block's first parameter is an element of the collection.
        ITERATES = %i[each each_with_index each_with_object reverse_each each_entry map collect map! collect! flat_map filter_map
                      select filter find_all reject find detect each_slice sort_by min_by max_by sum].freeze
        # Calls whose block, over a hash, takes each key and value.
        PAIRS = %i[each each_pair map collect flat_map filter_map select filter find_all reject find detect sort_by min_by
                   max_by sum].freeze
        # What these answer about a value never includes what it says.
        SHAPE = %i[class size length count empty? any? none? nil? present? blank?].freeze
        # All a read can still answer once a message went into fields the cop
        # cannot name.
        UNNAMED_SAFE_READS = (%i[id uuid] + SHAPE).freeze
        # The field name a write records when its keys are not literal.
        ANY_FIELD = :*
        SCOPES = %i[def defs class module sclass].freeze
        BLOCKS = %i[block numblock itblock].freeze
        CARRIES = { none: 0, exception: 1, text: 2 }.freeze
        # Code that may run without a write inside it, or run it again.
        BRANCHES = %i[if case case_match when in_pattern rescue resbody ensure and or while until while_post until_post
                      for block numblock itblock].freeze
        # A write in the first part of these runs before any other part.
        HEADED = %i[if case case_match and or while until].freeze
        LOOPS = %i[while until while_post until_post for].freeze
        # Blocks that run once. Any other block may be a loop.
        ONCE = %i[task namespace with_tenant transaction tap then yield_self synchronize with_lock instance_eval
                  instance_exec class_eval module_eval].freeze
        # Calls that write each element of a collection by what it says.
        SPILLS = %i[join to_s inspect].freeze
        # Calls that write each error they are given as its message.
        RENDERS = %i[to_sentence to_json as_json to_formatted_s to_fs].freeze
        # Reads that answer with a record's whole state, not one attribute.
        WHOLE_READS = (REVEALING + RENDERS + %i[attributes attributes_before_type_cast serializable_hash to_h to_hash to_s
                                                 errors changes previous_changes saved_changes changed_attributes
                                                 reload dup clone itself presence to_yaml to_xml pretty_inspect
                                                 changes_to_save attributes_in_database values deconstruct
                                                 deconstruct_keys to_query to_param with_indifferent_access
                                                 symbolize_keys stringify_keys deep_symbolize_keys deep_stringify_keys
                                                 deep_dup compact_blank instance_values instance_variables to_options
                                                 to_unsafe_h attributes_for_database entries keys invert sort min max
                                                 minmax sum tally to_set uniq compact flatten default hash members
                                                 freeze]).freeze
        CONTAINER_READS = %i[each enum_for each_value each_pair each_key each_entry each_with_index each_with_object each_slice
                             each_cons map collect flat_map collect_concat filter_map group_by partition chunk_while
                             slice_when zip inject reduce sole rehash compare_by_identity transform_values
                             transform_keys select_values extract_associated].freeze
        # A field's to_s and as_json are not here: a String's return the String itself.
        FRESH_READS = (SHAPE + RENDERS - %i[as_json] + %i[join inspect == != key? include?]).freeze
        # Calls whose one hash names the fields they write; any other call may
        # store what it is given anywhere.
        # Readings of the method before the cop stops following it.
        READINGS = 3
        HASH_MERGES = %i[merge! deep_merge! reverse_merge! update].freeze
        # Merges a record has none of, so a value reached through a field that
        # takes one is a hash.
        IN_PLACE_MERGES = %i[merge! deep_merge! reverse_merge!].freeze
        MERGES = (HASH_MERGES + %i[update!]).freeze
        MAPS = %i[map collect filter_map flat_map].freeze
        FORMATS = %i[format sprintf].freeze
        FIELD_READS = %i[[] fetch dig].freeze
        ELEMENT_READS = %i[[] fetch dig at].freeze
        IN_PLACE_MAPS = %i[map! collect!].freeze
        ELEMENT_EDITS = %i[[]= store merge! deep_merge! reverse_merge! sub! gsub! tr! replace].freeze
        LITERALS = %i[hash array sym str int float true false nil].freeze
        TRACKED_EDITS = (APPENDS + ELEMENT_EDITS + IN_PLACE_MAPS).uniq.freeze
        # What ErrorReportLog writes only when config.x.log_error_messages allows it.
        SAFE_LOGS = %i[describe message_of text_of location_of].freeze
        ARGUMENTS = %i[arg optarg restarg kwarg kwoptarg kwrestarg blockarg shadowarg].freeze

        # @return [void]
        def on_new_investigation
          @events = @declarations = @hash_keys = @seen = nil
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
          return true if %i[exception text].include?(held(node, carried))

          node.each_descendant(:send, :csend).any? { REVEALING.include?(it.method_name) } ||
            node.each_descendant(:lvar, :ivar).any? { carries_out?(it, carried) }
        end

        # Whether a variable, read as far as the calls that hand on what it
        # holds, writes what a value says.
        def carries_out?(var, carried)
          value = outermost(var, carried)
          holds = held(value, carried)
          case holds
          when :text then !shape?(value)
          when :exception then written_through_to_s?(value) || formatted?(value) || spilled?(value)
          else false
          end
        end

        def with_inner(holds, var, carried)
          inner = [ :inner, *variable(var) ]
          variable(var) && carried.key?(inner) ? join(holds, carried[inner]) : holds
        end

        # A read that cannot return a message stored into one of the local's
        # fields: its id, a field it was not written to, its shape, its ids.
        def clean_read?(var, carried)
          use = var.parent
          return false unless use&.call_type? && use.receiver.equal?(var)
          return unnamed_safe?(use) if any_field?(var, carried)
          return true if SHAPE.include?(use.method_name) || (id_like?(use.method_name) && !use.arguments?)
          return true if other_attribute?(use, var, carried)
          return !written_names(var, carried).include?(use.first_argument.value.to_sym) if field_read?(use)
          read = picked_field(use)
          return !written_names(var, carried).include?(read.first_argument.value.to_sym) if read

          ids_of?(use) || mapped_field_clean?(use, var, carried)
        end

        # A map that reads from each element only a field the elements were
        # not written to, as `rows.map { |row| row[:id] }`.
        def mapped_field_clean?(use, var, carried)
          block = use.block_node
          return false unless block && MAPS.include?(use.method_name) && block.type?(:block) && !block.body.nil?

          read = block.body
          param = params(block).first
          read.call_type? && field_read?(read) && read.arguments.one? && read.receiver&.lvar_type? &&
            read.receiver.children.first == param &&
            !written_names(var, carried).include?(read.first_argument.value.to_sym)
        end

        # A field read off one element picked out of a collection, as
        # `rows.first[:id]`, which reads what each element holds there.
        def picked_field(use)
          return unless one_element?(use) || (element_read?(use) && use.first_argument&.int_type?)

          pick = use.parent && BLOCKS.include?(use.parent.type) && use.parent.send_node.equal?(use) ? use.parent : use
          read = pick.parent
          read if read&.call_type? && read.receiver.equal?(pick) && field_read?(read)
        end

        # An attribute read by name off a local whose writes all named the
        # attributes they wrote, as `record.status` after
        # `record.update!(error_message: e.message)`.
        def other_attribute?(use, var, carried)
          names = written_names(var, carried)
          names.any? && (names - (carried[[ :attribute_names, *variable(var) ]] || [])).empty? &&
            plain_reader?(use, names) && handed_on_clean?(use, names)
        end

        def plain_reader?(call, names)
          name = call.method_name
          !call.arguments? && !call.block_node && names.none? { name.to_s.include?(it.to_s) || it.to_s.include?(name.to_s) } &&
            !WHOLE_READS.include?(name) && !KEEPS.include?(name) && !container_read?(name) &&
            !name.end_with?("=", "!") && name.match?(/\A[a-z_][a-z0-9_]*\??\z/)
        end

        # A reader may hand back the record itself, as `decorate` or `second`,
        # so a call on what it gave that names the written attribute reads it.
        def handed_on_clean?(use, names)
          node = use
          while (outer = node.parent)&.call_type? && outer.receiver.equal?(node)
            return false if names.include?(outer.method_name) ||
                            outer.arguments.any? { it.type?(:sym, :str) && names.include?(it.value.to_sym) }

            node = outer
          end
          true
        end

        # A Hash#update writes the same names a record's update! does, but a
        # hash's own readers, as `each_value`, hand back every value. A list,
        # not reflection: `bin/rubocop` loads less of ActiveSupport than tests.
        def container_read?(name) = CONTAINER_READS.include?(name) || name.start_with?("to_")

        def id_like?(name) = %i[id uuid].include?(name) || name.end_with?("_id")

        def ids_of?(use)
          return false unless %i[map collect pluck].include?(use.method_name) && use.arguments.one?

          read = use.first_argument
          read = read.children.first if read.block_pass_type?
          read&.sym_type? && id_like?(read.value)
        end

        def written_names(var, carried) = carried[[ :inner_names, *variable(var) ]] || []

        def any_field?(var, carried) = written_names(var, carried).include?(ANY_FIELD)

        def outermost(node, carried = {})
          loop do
            parent = node.parent
            if parent&.call_type? && parent.receiver.equal?(node) && (passes_on?(parent) || written_back?(parent, carried))
              node = parent
            elsif parent && BLOCKS.include?(parent.type) && parent.send_node.equal?(node) &&
                  KEEPS.include?(node.method_name)
              node = parent
            else
              return node
            end
          end
        end

        # An attribute read back after a write to it, as `record.error`
        # after `rescue => record.error`.
        def written_back?(call, carried)
          return false if call.arguments? || !variable(call.receiver)

          written_names(call.receiver, carried).include?(call.method_name) ||
            (any_field?(call.receiver, carried) && !unnamed_safe?(call))
        end

        # `count` and a predicate answer a number or a boolean whatever their
        # block does, unless the block breaks out with a value.
        def unnamed_safe?(call)
          name = call.method_name
          block = call.block_node
          scalar = (name == :count || name.end_with?("?")) && !breaks_with_value?(block&.body)
          !call.arguments? && (!block || scalar) && (UNNAMED_SAFE_READS.include?(name) || name.end_with?("?"))
        end

        # A `break` inside a nested block or loop leaves that, not this block.
        def breaks_with_value?(node)
          return false unless node.is_a?(RuboCop::AST::Node)
          return node.children.any? if node.break_type?
          return false if BLOCKS.include?(node.type) || %i[while until for while_post until_post].include?(node.type)

          node.children.any? { breaks_with_value?(it) }
        end

        def passes_on?(call)
          KEEPS.include?(call.method_name) || field_read?(call) || element_read?(call) || through_message?(call)
        end

        # What a variable, a call that hands on its elements, or a field read
        # off a hash holds: :exception, :text, :none, or nil when unknown. A
        # local named like an exception counts as one only when read bare, as
        # an exception has no fields or elements.
        def held(node, carried, named: true)
          return unless node.is_a?(RuboCop::AST::Node)

          if (key = variable(node))
            own = carried[key] || (:exception if named && exception_named?(key))
            return clean_read?(node, carried) ? own : with_inner(own, node, carried)
          end

          node = node.send_node if BLOCKS.include?(node.type)
          return unless node.call_type? && node.receiver
          if written_back?(node, carried)
            both = join(carried[[ :inner, *variable(node.receiver) ]], carried[variable(node.receiver)])
            return (SPILLS + RENDERS).include?(node.method_name) && both == :exception ? :text : both
          end

          fields = carried[[ :fields, *variable(node.receiver) ]] if field_read?(node)
          return fields[node.first_argument.value] if fields.is_a?(Hash)

          inside = held(node.receiver, carried, named: false)
          if KEEPS.include?(node.method_name) || field_read?(node) || element_read?(node) then inside
          elsif through_message?(node) && %i[exception text].include?(inside) then :text
          end
        end

        def exception_named?(key) = key.first == :lvar && EXCEPTION_NAMES.include?(key.last)

        def field_read?(call)
          return false unless FIELD_READS.include?(call.method_name) && call.first_argument&.type?(:sym, :str)

          call.arguments.size <= (call.method?(:fetch) ? 2 : 1)
        end

        # An element read by position or by a key that is not a literal, which
        # holds what the collection holds.
        def element_read?(call)
          return false unless ELEMENT_READS.include?(call.method_name) && call.arguments.any? && !field_read?(call)

          call.arguments.size <= (call.method?(:fetch) ? 2 : 1)
        end

        # A collection of exceptions mapped through `&:message`.
        def through_message?(call, maps = MAPS)
          return false unless call.block_argument?

          passed = call.last_argument.children.first
          maps.include?(call.method_name) && passed&.sym_type? &&
            (REVEALING.include?(passed.value) || SPILLS.include?(passed.value))
        end

        def shape?(value)
          parent = value.parent
          parent&.call_type? && parent.receiver.equal?(value) && SHAPE.include?(parent.method_name)
        end

        def written_through_to_s?(value)
          parent = value.parent
          return parent.parent&.dstr_type? if parent&.begin_type?

          return parent.first_argument.equal?(value) if parent && error_report_log?(parent, :capped)

          parent&.call_type? && parent.method?(:to_s) && parent.receiver.equal?(value)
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

        # A collection of exceptions joined, so each is written by its message.
        def spilled?(value)
          call = value.parent
          call&.call_type? && call.receiver.equal?(value) && (SPILLS + RENDERS).include?(call.method_name)
        end

        # What each local, block parameter and collection the line can see
        # may hold when it runs, as { [type, name] => kind }, with the fields
        # of a hash it was built as under [:fields, type, name]. A write that
        # always runs before the line replaces what came earlier; one in a
        # branch adds. A write later in a loop around the line adds as the
        # loop starts, so a write that always runs between there and the
        # line still replaces it.
        def carried_at(line) = known_at(line).compact

        # What carried_at gives, with a local whose kind is unknown kept as nil
        # rather than left out.
        def known_at(line)
          from = line.source_range.begin_pos
          around = line.each_ancestor.to_set { it.object_id }
          reached = events.filter_map do |event|
            next unless visible?(event, line)
            next [ event, event[:at] ] if event[:at] < from

            round = loop_around(event[:node], around)
            next [ event, round.source_range.begin_pos ] if round && !fresh_each_pass?(event, round)

            later = deferred_around(line, event)
            [ event, later.source_range.begin_pos ] if later
          end
          reached.each_with_index.sort_by { |(_, at), index| [ at, index ] }
                 .each_with_object({}) do |((event, _), _), carried|
            if event[:at] < from && !event[:adds] && always?(event[:node], around)
              replace(carried, event)
            else
              add(carried, event)
            end
          end
        end

        def replace(carried, event)
          names = [ :inner_names, *event[:key] ]
          attributes = [ :attribute_names, *event[:key] ]
          carried[names] -= [ event[:clears] ] if event[:clears] && carried[names]
          carried[attributes] -= [ event[:clears] ] if event[:clears] && carried[attributes]
          if !event[:keeps_inner] || carried[names] == []
            carried.delete([ :inner, *event[:key] ])
            carried.delete(names)
            carried.delete(attributes)
          end
          carried[slot(event)] = event[:kind]
          carried[[ :fields, *event[:key] ]] = event[:fields] || :unknown
        end

        def add(carried, event)
          key = event[:key]
          carried[slot(event)] = join(carried[slot(event)], event[:kind])
          carried[[ :inner_names, *key ]] = (carried[[ :inner_names, *key ]] || []) | Array(event[:field]) if event[:field]
          attributes = [ :attribute_names, *key ]
          if event[:attribute]
            carried[attributes] = (carried[attributes] || []) | Array(event[:field])
          elsif event[:field] && carried[attributes]
            carried[attributes] -= Array(event[:field])
          end
          fields = [ :fields, *key ]
          added = event[:fields] || :unknown
          carried[fields] = carried.key?(fields) ? merged(carried[fields], added) : added
        end

        # A write into a field of a local the cop does not follow as a hash,
        # such as a record, is kept apart from the local itself: it reaches a
        # field read or the whole local, never another attribute such as `id`.
        def slot(event) = event[:inner] ? [ :inner, *event[:key] ] : event[:key]

        def merged(one, other)
          return :unknown unless one.is_a?(Hash) && other.is_a?(Hash)

          (one.keys | other.keys).to_h { [ it, join(one[it], other[it]) ] }
        end

        # What a value holds when it may hold either: the stronger, except
        # that safe and unknown make unknown.
        def join(one, other)
          both = [ one, other ]
          strongest = both.compact.max_by { CARRIES[it] }
          strongest == :none && both.include?(nil) ? nil : strongest
        end

        def always?(node, around)
          chain = [ node, *node.each_ancestor.take_while { !around.include?(it.object_id) } ]
          meet = chain.last.parent
          chain.push(meet) if meet
          chain.each_cons(2).all? do |child, parent|
            !BRANCHES.include?(parent.type) || runs_first?(parent, child, around)
          end
        end

        # Whether code in this part of a branch always runs before what
        # follows it: the head of an `if` or a loop, an `ensure` clause, or a
        # `for` target for a line inside the loop, as an empty collection
        # never sets it.
        def runs_first?(parent, child, around)
          return parent.children.first.equal?(child) && around.include?(parent.object_id) if parent.for_type?

          (HEADED.include?(parent.type) && parent.children.first.equal?(child)) ||
            (parent.ensure_type? && parent.children.last.equal?(child))
        end

        # A block around the line that may run after a write that follows it,
        # such as an `after_commit` callback or a lambda.
        def deferred_around(line, event)
          line.each_ancestor(*BLOCKS).find do |block|
            break unless scope_of(block).equal?(scope_of(line))

            deferred?(block.send_node) && event[:at] >= block.source_range.end_pos
          end
        end

        def deferred?(call)
          name = call.method_name
          %i[lambda proc define_method at_exit subscribe monitor trap].include?(name) ||
            name.start_with?("after_", "before_", "on_") ||
            (%i[new start fork].include?(name) && call.receiver&.const_type? &&
              %i[Thread Proc Fiber].include?(call.receiver.short_name))
        end

        def loop_around(node, around)
          node.each_ancestor.find do |ancestor|
            break if SCOPES.include?(ancestor.type)

            loop?(ancestor) && around.include?(ancestor.object_id)
          end
        end

        # A local first declared inside a block is a new one each time the
        # block runs, so a write later in it never reaches an earlier line.
        def fresh_each_pass?(event, round)
          return false unless BLOCKS.include?(round.type)
          return false if memo?(event)

          return false if round.each_descendant(:retry, :redo).any?

          home = event[:inside] || declared_in(event)
          home && (home.equal?(round) || home.each_ancestor(*BLOCKS).any? { it.equal?(round) })
        end

        # The memo of `each_with_object` or `inject` is the same object on
        # every pass, so a write on one pass reaches the next.
        def memo?(event)
          name = event[:key].last
          event[:node].each_ancestor(*BLOCKS).any? do |block|
            names = params(block)
            case block.send_node.method_name
            when :each_with_object then names[1] == name
            when :inject, :reduce then names[0] == name
            else false
            end
          end
        end

        def loop?(node)
          LOOPS.include?(node.type) || (BLOCKS.include?(node.type) && !ONCE.include?(node.send_node.method_name))
        end

        # Every write in the file. A write later in a loop can reach a copy
        # made earlier in it, so the writes are read again with all of them
        # in view, until what they carry settles. Each reading that changes
        # the summary adds a write or a kind, so the readings stop once they
        # outnumber the writes seen, even when a block parameter keeps gaining
        # and losing a kind.
        def events
          @events ||= begin
            @events = list = []
            processed_source.ast&.each_node { record(it, list) }
            readings = [ list ]
            while readings.size <= READINGS
              @events = list
              again = []
              processed_source.ast&.each_node { record(it, again) }
              break if summary(again) == summary(list)

              readings << (list = again)
            end
            readings.size > READINGS ? settled(strongest(readings)) : list
          end
        end

        # Readings that never agreed go on from here only by adding to what
        # some reading gave, so they settle on the strongest of each. Past the
        # cap the cop cannot tell, so every write in a method still changing
        # carries a message.
        def settled(list)
          before = list
          READINGS.times do
            @events = list
            again = []
            processed_source.ast&.each_node { record(it, again) }
            joined = strongest([ list, again ])
            return list if summary(joined) == summary(list)

            before, list = list, joined
          end
          seen = summary(before).to_set
          unsettled = list.reject { seen.include?(it.except(:node, :inside)) }.to_set { method_of(it[:node]) }
          list.map { unsettled.include?(method_of(it[:node])) ? it.merge(kind: :text, fields: it[:fields] && :unknown) : it }
        end

        def method_of(node)
          node.each_ancestor(:def, :defs).first ||
            [ node, *node.each_ancestor ].find { it.parent.nil? || (it.parent.begin_type? && it.parent.parent.nil?) }
        end

        # Each write of the readings given, holding the strongest of what any
        # of them gave it.
        def strongest(readings)
          readings.flatten.group_by { it.values_at(:node, :key, :inner, :field).tap { |id| id[0] = id[0].object_id } }
                  .map do |_, writes|
                    writes.reduce do |one, other|
                      fields = one[:fields] && other[:fields] ? merged(one[:fields], other[:fields]) : one[:fields] || other[:fields]
                      one.merge(kind: join(one[:kind], other[:kind]), fields:)
                    end
                  end
        end

        def summary(list) = list.map { it.except(:node, :inside) }

        def record(node, events)
          case node.type
          when :lvasgn, :ivasgn
            value = node.children[1]
            events << assigned(node, value, carried_at(node)) if value
          when :masgn
            spread(node, events)
          when :or_asgn, :and_asgn, :op_asgn
            target = node.children.first
            carries = kind(node.children.last, carried_at(node))
            if target.type?(:lvasgn, :ivasgn)
              events << event(target, carries).merge(adds: true)
            elsif target.call_type? && field_read?(target) && (key = variable(target.receiver))
              events << { key:, at: node.source_range.begin_pos, kind: carries, node:, adds: true,
                          inner: !hash_followed?(node, key), field: field_name(target) }
            elsif target.call_type? && element_read?(target) && (key = variable(target.receiver))
              carries = target.arguments.map { kind(it, carried_at(node)) }.reduce(carries) { join(_1, _2) }
              events << { key:, at: node.source_range.begin_pos, kind: carries, node:, adds: true }
            elsif target.send_type? && !target.arguments? && variable(target.receiver) && carries && carries != :none
              field_written(target, carries, events, attribute: true, at: node.source_range.end_pos)
            end
          when :resbody
            rescued = node.children[1]
            events << event(rescued, :exception) if rescued&.type?(:lvasgn, :ivasgn)
            field_written(rescued, :exception, events) if rescued&.send_type?
          when :for
            target = node.children.first
            events << event(target, held(node.children[1], carried_at(node), named: false)) if target.type?(:lvasgn, :ivasgn)
          when :send, :csend
            set(node, events) || appended(node, events)
          when :lvar, :ivar
            escaped(node, events)
          when *BLOCKS
            element(node, events)
          end
        end

        def assigned(target, value, carried) = event(target, kind(value, carried), fields(value, carried))

        # `a, b = x, y` gives each target its own value; `a, b = x` gives
        # each the whole of x.
        def spread(node, events)
          targets, value = *node
          carried = carried_at(node)
          values = value.children if value.array_type? && value.children.none?(&:splat_type?)
          slots = targets.children
          splat = slots.index(&:splat_type?)
          extra = values && splat ? values.size - slots.size : 0
          slots.each_with_index do |slot, index|
            target = slot.splat_type? ? slot.children.first : slot
            carries = spread_kind(values, value, index, splat, extra, carried)
            written(target, carries, events, value.source_range.end_pos)
          end
        end

        # A nested `(a, b)` takes a part of its value the cop does not split
        # further, so each of its targets takes the kind of the whole.
        # Ruby runs the whole right-hand side before it writes any target.
        def written(target, carries, events, at)
          if target&.type?(:lvasgn, :ivasgn)
            events << event(target, carries).merge(at:)
          elsif target&.send_type?
            field_written(target, carries, events, at:)
          elsif target&.mlhs_type?
            target.children.each { written(it.splat_type? ? it.children.first : it, carries, events, at) }
          end
        end

        # What one target takes: its own value, or every value a `*rest` takes.
        def spread_kind(values, value, index, splat, extra, carried)
          return kind(value, carried) unless values
          return (values[index, extra + 1] || []).map { kind(it, carried) }.reduce(:none) { join(_1, _2) } if index == splat

          part = values[splat && index > splat ? index + [ extra, -1 ].max : index]
          part && kind(part, carried)
        end

        # An attribute a setter writes on a local, as `record.last_error =`,
        # which a read of that attribute gives back.
        def set(node, events)
          return unless node.setter_method? && !node.method?(:[]=) && node.arguments.one? && variable(node.receiver)
          return if node.parent&.mlhs_type? || node.parent&.op_asgn_type? || node.parent&.or_asgn_type? || node.parent&.and_asgn_type?

          carries = kind(node.first_argument, carried_at(node))
          return true unless carries && carries != :none
          return attributes_set(node, carries, events) if node.method?(:attributes=)

          field_written(node, carries, events, attribute: true, at: node.source_range.end_pos)
          true
        end

        # `attributes=` writes the keys its hash names, as `update!` does.
        def attributes_set(node, carries, events)
          events << { key: variable(node.receiver), at: node.source_range.end_pos, kind: carries, node:, adds: true,
                      inner: true, field: named_keys(node, carried_at(node)) || ANY_FIELD, attribute: true }
          true
        end

        def appended(node, events)
          return if node.parent&.mlhs_type? || (node.parent&.resbody_type? && node.parent.children[1].equal?(node))

          root = start = root_of(node.receiver)
          through_element = element_source(root) || picked?(node.receiver)
          own = element_source(root) && variable(root)
          seen = Set.new
          while (source = element_source(root)) && seen.add?(source.object_id)
            root = root_of(source)
          end
          key = variable(root)
          name = node.method_name
          return unless (key || own) && (APPENDS.include?(name) || STORES.include?(name) || mutates?(node))

          known = known_at(node)
          carried = known.compact
          param = element_source(start)
          via_field = param && !node.receiver.equal?(start)
          param_written(node, own, carried, events) if own && (element_edit?(node) || (param && (mutates?(node) || via_field)))
          return unless key

          return mapped(node, key, events, root) if IN_PLACE_MAPS.include?(name) && remaps_to_messages?(node, carried)
          return if through_element && !element_edit?(node) && !via_field && (!node.arguments? || !followed?(node, key, carried))
          return through_field(node, key, carried, events, root) unless root.equal?(node.receiver)

          fields = carried[[ :fields, *key ]]
          keyed = node.method?(:[]=) || node.method?(:store)
          store = (STORES.include?(name) && (keyed || node.method?(:merge!) || fields.is_a?(Hash))) ||
                  (KEYED_MERGES.include?(name) && fields.is_a?(Hash))
          return changed(node, key, carried, events) unless APPENDS.include?(node.method_name) || store

          carries = carried_by(keyed ? node.arguments.drop(1) : node.arguments, carried, key)
          return unless carries || known.key?(key) || store

          event = { key:, at: node.source_range.begin_pos, kind: carries, node: }
          event[:fields] = fields.is_a?(Hash) ? stored(node, carried, fields) : :unknown if store
          event[:keeps_inner] = true
          event[:clears] = field_name(node) if keyed && node.first_argument&.sym_type? && every_write_seen?(node, key)
          if keyed && node.first_argument&.type?(:sym, :str) && !fields.is_a?(Hash) && !hash_followed?(node, key)
            event.merge!(adds: true, inner: true, kind: carried_by(node.arguments.drop(1), carried, nil),
                         field: field_name(node))
          elsif (merged = merged_keys(node)) && !fields.is_a?(Hash) && !hash_followed?(node, key)
            event.merge!(adds: true, inner: true, kind: carried_by(node.arguments, carried, nil), field: merged)
          end
          events << event
        end

        # The local a value was read off, through field reads and the calls
        # that return its elements: `ctx[:list].first` is read off `ctx`.
        def root_of(node)
          loop do
            node = node.send_node if node && BLOCKS.include?(node.type) && one_element?(node.send_node)
            return node unless node&.call_type? && (field_read?(node) || element_read?(node) || one_element?(node))

            node = node.receiver
          end
        end

        # `first` or `min_by` given a count returns a new array, not an element.
        def one_element?(call) = ELEMENTS.include?(call.method_name) && call.arguments.all?(&:block_pass_type?)

        # Whether a value is one element picked out of a collection, by
        # position or by search.
        def picked?(node)
          node = node.send_node if node && BLOCKS.include?(node.type)
          return false unless node&.call_type?
          return true if element_read?(node) || one_element?(node)

          field_read?(node) && picked?(node.receiver)
        end

        # Where a block parameter's value comes from when the block iterates
        # over a collection: `l` in `list.each { |l| ... }` is an element of
        # `list`, so a change to `l` changes it.
        def element_source(var)
          return unless var&.lvar_type?

          name = var.children.first
          block = var.each_ancestor(*BLOCKS).find { params(it).include?(name) && inside_body?(var, it) }
          return unless block && params(block).first == name && ITERATES.include?(block.send_node.method_name)
          return if rebound?(name, block, var)
          return if block.send_node.method?(:each_slice)

          block.send_node.receiver
        end

        # A parameter assigned in the block before this use no longer names
        # the collection's element.
        def rebound?(name, block, var)
          block.body.each_node(:lvasgn).any? { it.name == name && it.source_range.end_pos <= var.source_range.begin_pos }
        end

        # Whether a node sits in a block's body, where its parameters are
        # in scope, rather than in the call the block is given to.
        def inside_body?(node, block)
          child = [ node, *node.each_ancestor ].find { it.parent.equal?(block) }
          child.equal?(block.body)
        end

        # `map!` through `&:message`, or with a block that writes a message,
        # turns each element into what it says, whatever the collection held.
        # `&:to_s` does so only on a collection known to hold exceptions.
        def remaps_to_messages?(node, carried)
          body = node.block_node&.body
          returned = body&.begin_type? ? body.children.last : body
          return revealing?(returned, carried_at(returned)) if returned
          return false unless through_message?(node, IN_PLACE_MAPS)

          REVEALING.include?(node.last_argument.children.first.value) ||
            %i[exception text].include?(held(node.receiver, carried, named: false))
        end

        def mapped(node, key, events, root)
          event = { key:, at: node.source_range.begin_pos, kind: :text, node:, adds: true }
          field = root_field(node.receiver, root) unless root.equal?(node.receiver)
          field = nil unless field && every_write_seen?(node, key)
          events << (field ? event.merge(inner: true, field:) : event)
        end

        # A write to a field of a local by `a[:k], b = ...` or `rescue =>
        # a[:k]`, whose value the call itself does not hold.
        def field_written(target, carries, events, attribute: false, at: target.source_range.begin_pos)
          key = variable(target.receiver)
          return unless key

          field = field_name(target)
          events << { key:, at:, kind: carries, node: target, adds: true,
                      inner: !field.nil? && !hash_followed?(target, key), field:, attribute: }
        end

        def carried_by(values, carried, key) = values.map { kind(it, carried) }.reduce(carried[key]) { join(_1, _2) }

        def mutates?(call) = call.method_name.end_with?("!") || call.method?(:replace)

        # A write into a field or an element of a local, such as
        # `ctx[:notes] << x`. Two fields may share one object, so every
        # field of a literal hash becomes unknown.
        def through_field(node, key, carried, events, root)
          event = { key:, at: node.source_range.begin_pos, kind: carried_by(node.arguments, carried, key), node:, adds: true }
          keyed = (node.method?(:[]=) || node.method?(:store)) && node.first_argument&.type?(:sym, :str)
          merged = merged_keys(node, IN_PLACE_MERGES)
          top = root_field(node.receiver, root)
          return events << event if top && (merged || through_picked?(node.receiver, root)) && !every_write_seen?(node, key)

          if (keyed || merged) && top
            event.merge!(inner: true, kind: carried_by(keyed ? node.arguments.drop(1) : node.arguments, carried, nil), field: top)
          elsif keyed && (field = written_field(node, root))
            event.merge!(inner: true, kind: carried_by(node.arguments.drop(1), carried, nil), field:)
          elsif merged && element_of?(node.receiver, root)
            event.merge!(inner: true, field: merged)
          end
          events << event
        end

        def through_picked?(node, root)
          node = node.receiver while node.call_type? && !node.equal?(root) && field_read?(node)
          node.call_type? && !node.equal?(root)
        end

        # The keys a merge writes, from one literal hash with literal keys.
        def merged_keys(call, names = HASH_MERGES)
          return unless names.include?(call.method_name) && call.arguments.one?

          hash = call.first_argument
          hash.pairs.map { it.key.value.to_sym } if hash.hash_type? && hash.children.all? { it.pair_type? && it.key.type?(:sym, :str) }
        end

        # The field of the local a value was read off, through the elements
        # of a collection in that field: `:list` for `c` in
        # `ctx[:list].each { |c| ... }` or for `ctx[:list].first`.
        def root_field(node, root)
          seen = Set.new
          while node && seen.add?(node.object_id)
            node = node.send_node if BLOCKS.include?(node.type)
            if node.lvar_type?
              return if variable(node) == variable(root)

              node = element_source(node)
            elsif node.call_type? && field_read?(node) && variable(node.receiver) == variable(root)
              return node.first_argument.value.to_sym
            elsif node.call_type?
              node = node.receiver
            else
              return
            end
          end
        end

        # An element taken straight from the root, by a block over it or by a
        # literal index or key.
        def element_of?(node, root)
          node = node.send_node if BLOCKS.include?(node.type)
          return variable(element_source(node)) == variable(root) if node.lvar_type?

          node.call_type? && variable(node.receiver) == variable(root) &&
            (one_element?(node) || (element_read?(node) && node.first_argument&.type?(:sym, :str, :int)))
        end

        # The field of the local a write lands in: the key it names when it
        # writes a block parameter, or the first field read off the local
        # when it writes deeper, as `ctx[:a]` in `ctx[:a][:b] =`.
        def written_field(node, root)
          return field_name(node) unless node.receiver.call_type?

          top = node.receiver
          top = top.receiver while top.receiver&.call_type?
          top.first_argument.value.to_sym if top.receiver.equal?(root) && field_read?(top)
        end

        # A write into a block parameter also reaches the parameter itself,
        # for the rest of the block.
        def param_written(node, key, carried, events)
          events << { key:, at: node.source_range.begin_pos, kind: carried_by(node.arguments, carried, key), node:,
                      adds: true }
        end

        # The attribute a write names: `last_error` for `run[:last_error] =`
        # or `record.last_error =`, so reading it back reads the message.
        def field_name(call)
          return call.method_name.to_s.delete_suffix("=").to_sym unless FIELD_READS.include?(call.method_name) ||
                                                                        call.method?(:[]=) || call.method?(:store)

          call.first_argument.value.to_sym if call.first_argument&.type?(:sym, :str)
        end

        def hash_followed?(node, key) = hash_keys.include?(scoped(node, key))

        def followed?(node, key, carried) = carried.key?(key) || hash_keys.include?(scoped(node, key))

        # A write that puts its value into an element itself. Any other call
        # on an element, such as a record's `update!` or `fail!`, may only
        # save it, so a collection the cop does not follow stays as it was,
        # as does any collection when the call is given no value.
        def element_edit?(call)
          APPENDS.include?(call.method_name) || ELEMENT_EDITS.include?(call.method_name)
        end

        # A call that changes in place a local the cop follows, such as
        # `deep_merge!` or `replace`. A local it does not follow, such as a
        # record, stays as it was.
        def changed(node, key, carried, events)
          return merged_into(node, key, carried, events) unless followed?(node, key, carried)
          return unless mutates?(node)

          events << { key:, at: node.source_range.begin_pos, kind: carried_by(node.arguments, carried, key), node:,
                      adds: true }
        end

        # A merge into a local the cop does not follow, such as a hash handed
        # in or a record: once a message goes in, the fields a literal hash
        # names hold it, or any field when the keys are not literal.
        def merged_into(node, key, carried, events)
          carries = carried_by(node.arguments, carried, nil)
          return unless stores_into?(node) && carries && carries != :none

          events << { key:, at: node.source_range.begin_pos, kind: carries, node:, adds: true, inner: true,
                      field: named_keys(node, carried) || ANY_FIELD, attribute: node.method?(:update!) || node.method?(:update) }
        end

        # A bang call given only a message sends it; one given a hash of
        # attributes, as `job.fail!(reason: e.message)`, may keep them.
        def stores_into?(call)
          MERGES.include?(call.method_name) || STORES.include?(call.method_name) || call.method?(:replace) ||
            (mutates?(call) && call.arguments.any?(&:hash_type?))
        end

        # The literal keys of the one hash a call is given whose values may
        # hold a message: `error_message`, not `status`, in
        # `update!(status: :failed, error_message: e.message)`.
        def named_keys(call, carried)
          return unless MERGES.include?(call.method_name) || call.method?(:attributes=)

          hash = call.first_argument if call.arguments.one?
          return unless hash&.hash_type? && hash.children.all? { it.pair_type? && it.key.type?(:sym, :str) }

          hash.pairs.select { revealing?(it.value, carried) || %i[exception text].include?(kind(it.value, carried)) }
              .map { it.key.value.to_sym }
        end

        # A literal hash's fields after a write to them.
        def stored(node, carried, current)
          if node.method?(:merge!) || node.method?(:update)
            added = node.arguments.one? && fields(node.first_argument, carried)
            return added ? current.merge(added) : :unknown
          end
          if KEYED_MERGES.include?(node.method_name)
            added = node.arguments.one? && fields(node.first_argument, carried)
            return added ? current.merge(added) { |_, held, given| join(held, given) } : :unknown
          end

          field = node.first_argument
          return :unknown unless node.arguments.size == 2 && field.type?(:sym, :str)

          current.merge(field.value => kind(node.last_argument, carried))
        end

        # A literal hash used any way but a field read or a write the cop
        # follows may change where it cannot see, through `||=` on a field, a
        # mutating call, or a second name, so its fields are no longer known.
        def escaped(var, events)
          key = variable(var)
          return unless hash_keys.include?(scoped(var, key))

          use = var.parent
          if use&.call_type? && use.receiver.equal?(var)
            return if STORES.include?(use.method_name) || KEYED_MERGES.include?(use.method_name) ||
                      SHAPE.include?(use.method_name)
            return if field_read?(use) && read_in_place?(use)
          end
          events << { key:, at: var.source_range.begin_pos, kind: nil, node: var, adds: true }
        end

        # A field read whose value is only written, or read further, so no
        # second name for it can change it.
        def read_in_place?(read)
          use = read.parent
          return true if use.nil? || use.dstr_type? || (use.begin_type? && use.parent&.dstr_type?)
          if use.call_type? && use.receiver.equal?(read)
            return true unless ELEMENTS.include?(use.method_name) || element_read?(use)

            return !edited?(use)
          end
          return true if use.call_type? && (log_call?(use) || console_call?(use))

          false
        end

        # Whether an element picked out of a field is written through.
        def edited?(pick)
          use = pick.parent
          return false unless use&.call_type? && use.receiver.equal?(pick)
          return edited?(use) if ELEMENTS.include?(use.method_name) || element_read?(use)

          APPENDS.include?(use.method_name) || ELEMENT_EDITS.include?(use.method_name) || mutates?(use)
        end

        def hash_keys
          (@hash_keys ||= {})[[ @events.object_id, @events.size ]] ||=
            @events.filter_map { scoped(it[:node], it[:key]) if it[:fields].is_a?(Hash) }.to_set
        end

        def scoped(node, key) = [ scope_of(node)&.object_id, key ]

        # A block over a collection that holds a message carries it into its
        # first parameter, inside that block only.
        def element(block, events)
          call = block.send_node
          return unless ITERATES.include?(call.method_name)

          carries = held(call.receiver, carried_at(block), named: false)
          names = block.block_type? ? block.argument_list.reject(&:shadowarg_type?).map(&:name) : params(block)
          hash = pair_source(call.receiver)
          pairs = names.size > 1 && PAIRS.include?(call.method_name) && (key = variable(hash)) && hash_followed?(hash, key)
          targets = pairs ? [ names[1] ] : unpacked(block)
          targets.unshift(names.first) if pairs && keys_carry?(hash)
          return unless carries

          targets.compact.each do |name|
            events << { key: [ :lvar, name ], at: block.source_range.begin_pos, kind: carries, node: block, inside: block }
          end
        end

        # The hash whose pairs a chain through `sort_by` or another of
        # SORTS_PAIRS hands on, so a block over the chain still takes a key and
        # a value. Other chains keep the receiver, so they are judged as before
        # those calls handed on what a collection holds.
        def pair_source(node)
          start = node
          sorted = false
          loop do
            call = node&.call_type? ? node : (node.send_node if node && BLOCKS.include?(node.type))
            break unless call&.receiver && keeps_pairs?(call)

            sorted ||= SORTS_PAIRS.include?(call.method_name)
            node = call.receiver
          end
          sorted ? node : start
        end

        # `first(3)` hands on pairs, where `first` and `sample(random: rng)`
        # hand on one.
        def keeps_pairs?(call)
          PAIR_KEEPS.include?(call.method_name) ||
            (COUNTED.include?(call.method_name) && call.arguments.any? { !it.block_pass_type? && !it.hash_type? })
        end

        # The parameters that take each element: every one of a tuple the
        # block unpacks, as the cop cannot tell which item holds the message,
        # but not the index or memo `each_with_index` and `each_with_object`
        # add.
        def unpacked(block)
          extra = %i[each_with_index each_with_object].include?(block.send_node.method_name)
          return extra ? %i[_1] : (1..block.children[1]).map { :"_#{it}" } if block.numblock_type?
          return params(block) unless block.block_type?

          names = block.arguments.reject(&:shadowarg_type?).map do
            it.mlhs_type? ? it.each_descendant(:arg, :restarg).map(&:name).compact : [ it.name ]
          end
          extra ? names.first.to_a : names.flatten
        end

        # Whether a message went into a hash as one of its keys, as in
        # `seen.merge!(e.message => 1)`.
        def keys_carry?(hash)
          hash_writes(hash).any? { |node| hash_keys_of(node, variable(hash)).any? { revealing?(it, carried_at(it)) } }
        end

        # Whether the method holds every write to what a local holds: the
        # local is no parameter, is only ever assigned a literal of literals,
        # and each read of it reaches only the fields and elements `root_of`
        # walks back to it, then ends in a write the cop records or in a read
        # that hands nothing on.
        def every_write_seen?(node, key)
          return false unless key&.first == :lvar && (scope = scope_of(node))

          (@seen ||= {})[[ scope.object_id, key ]] ||= begin
            name = key.last
            assigns = scope.each_node(:lvasgn).select { it.name == name && scope_of(it).equal?(scope) }
            reads = scope.each_node(:lvar).select { it.children.first == name && scope_of(it).equal?(scope) }
            bound = scope.each_node(*ARGUMENTS, :match_var).any? { it.children.first == name }
            !bound && assigns.any? && assigns.all? { held_literal?(assigned_value(it)) } && reads.all? { stays_in_method?(it) }
          end
        end

        def assigned_value(asgn)
          return asgn.expression if asgn.expression

          asgn.parent.children.last if asgn.parent&.type?(:or_asgn, :and_asgn, :op_asgn)
        end

        def held_literal?(value)
          value&.type?(*LITERALS) && value.each_descendant.all? { it.type?(*LITERALS, :pair) }
        end

        # Field names are kept as symbols, so a string key mixes two fields.
        def stays_in_method?(read)
          top = read
          while (call = top.parent)&.call_type? && call.receiver.equal?(top) && root_of(call).equal?(read)
            return false if call.first_argument&.str_type?

            top = call
          end
          use = top.parent
          return true if use&.call_type? && use.receiver.equal?(top) && !use.block_node && !use.block_argument? &&
                         (FRESH_READS.include?(use.method_name) || (use.method?(:to_s) && top.equal?(read)))
          return discarded?(use) if use&.call_type? && use.receiver.equal?(top) && recorded_write?(use, top.equal?(read))

          ends_here?(top)
        end

        def recorded_write?(call, own)
          return false if call.first_argument&.str_type?
          return stores_own?(call.arguments.drop(1)) if call.method?(:[]=) || call.method?(:store)
          return stores_own?(call.arguments) if own && MERGES.include?(call.method_name)

          TRACKED_EDITS.include?(call.method_name) && !call.block_node && stores_own?(call.arguments)
        end

        # Values no other code can hold, so two fields never share one.
        def stores_own?(values)
          values.all? do |value|
            held_literal?(value) || value.type?(:str, :dstr) || (value.send_type? && REVEALING.include?(value.method_name)) ||
              (value.block_pass_type? && value.children.first&.sym_type?) ||
              (value.hash_type? && value.pairs.all? { stores_own?([ it.value ]) })
          end
        end

        def discarded?(call)
          use = call.parent
          return false unless use
          return use.children.last != call if use.begin_type? || use.kwbegin_type?

          (%i[def defs] + BLOCKS).include?(use.type) && use.body.equal?(call) &&
            (!BLOCKS.include?(use.type) || %i[each each_with_index reverse_each times].include?(use.send_node.method_name))
        end

        def ends_here?(value)
          use = value.parent
          return true if use&.type?(:if, :while, :until) && use.condition.equal?(value)
          return true if use&.type?(:or_asgn, :and_asgn, :op_asgn) && use.children.first.equal?(value)
          return true if use&.call_type? && (log_call?(use) || console_call?(use)) && use.arguments.include?(value)
          return true if use&.begin_type? && use.parent&.dstr_type?

          use&.dstr_type? || false
        end

        # The writes that may run before a read of a hash: to the same local,
        # earlier in its scope, after a callback the read sits in, or later in
        # a loop around the read that keeps the local from one pass to the
        # next.
        def hash_writes(hash)
          around = hash.each_ancestor.to_set { it.object_id }
          home = declared_in({ key: variable(hash), node: hash })
          (scope_of(hash) || processed_source.ast).each_node(:send, :csend, :lvasgn, :ivasgn, :or_asgn, :and_asgn, :op_asgn)
            .select do |node|
              write = { key: variable(hash), node: }
              next false unless scope_of(node).equal?(scope_of(hash)) && declared_in(write).equal?(home)
              next true if node.source_range.begin_pos < hash.source_range.begin_pos

              round = loop_around(node, around)
              (round && !fresh_each_pass?(write, round)) || deferred_around(hash, { at: node.source_range.begin_pos })
            end
        end

        def hash_keys_of(node, key)
          if node.type?(:or_asgn, :and_asgn, :op_asgn)
            target = node.children.first
            target.call_type? && variable(target.receiver) == key ? [ target.first_argument ].compact : []
          elsif node.type?(:lvasgn, :ivasgn)
            assigned = [ node.lvasgn_type? ? :lvar : :ivar, node.name ]
            assigned == key && node.expression&.hash_type? ? node.expression.pairs.map(&:key) : []
          elsif variable(node.receiver) != key then []
          elsif node.method?(:[]=) || node.method?(:store) then [ node.first_argument ].compact
          elsif (STORES + KEYED_MERGES).include?(node.method_name)
            node.arguments.select(&:hash_type?).flat_map { it.pairs.map(&:key) }
          else []
          end
        end

        def kind(value, carried)
          if error_report_log?(value, :capped)
            given = value.first_argument && kind(value.first_argument, carried)
            return given == :exception ? :text : given
          end

          holds = held(value, carried)
          return holds if %i[exception text].include?(holds)
          return :text if revealing?(value, carried)
          return :exception if values_of(value).any? { kind(it, carried) == :exception }

          return :none if value.call_type? && SHAPE.include?(value.method_name)

          :none if holds == :none || safe?(value, carried) || literal_of_safe_values?(value, carried)
        end

        def literal_of_safe_values?(value, carried)
          return false unless value.array_type? || (value.hash_type? && value.children.all?(&:pair_type?))

          values_of(value).all? { kind(it, carried) == :none }
        end

        def values_of(value)
          return value.children if value.array_type?
          return value.pairs.map(&:value) if value.hash_type?

          []
        end

        # A string with nothing revealing in it, or what ErrorReportLog writes
        # under the logging flag.
        def safe?(value, carried = {})
          value.type?(:str, :sym) || SAFE_LOGS.any? { error_report_log?(value, it) } ||
            (value.dstr_type? && value.children.all? { it.str_type? || safe_part?(it, carried) })
        end

        def safe_part?(part, carried)
          part.begin_type? && part.children.all? { kind(it, carried) == :none }
        end

        def error_report_log?(call, name)
          call.send_type? && call.method?(name) && call.receiver&.const_type? && call.receiver.short_name == :ErrorReportLog
        end

        # What each field of a hash built with literal keys holds.
        def fields(value, carried)
          return unless value.hash_type? && value.children.all? { it.pair_type? && it.key.type?(:sym, :str) }

          value.pairs.to_h { [ it.key.value, kind(it.value, carried) ] }
        end

        def event(node, kind, fields = nil)
          type = node.type == :lvasgn ? :lvar : :ivar
          { key: [ type, node.children.first ], at: node.source_range.begin_pos, kind:, fields:, node: }
        end

        # Whether the line can see the variable the write wrote: in the same
        # local scope, not hidden by a block parameter of the same name, and
        # inside the block the variable was declared in, as a write in a
        # nested block reaches a variable declared outside it.
        def visible?(event, line)
          return false unless scope_of(event[:node]).equal?(scope_of(line))
          return false if shadowed?(event, line)

          home = event[:inside] || declared_in(event)
          home.nil? || line.each_ancestor(*BLOCKS).any? { it.equal?(home) }
        end

        def shadowed?(event, line)
          type, name = event[:key]
          return false unless type == :lvar

          written = event[:node].each_ancestor(*BLOCKS).to_a.push(event[:node])
          line.each_ancestor(*BLOCKS).any? do |block|
            params(block).include?(name) && written.none? { it.equal?(block) }
          end
        end

        def params(block) = { numblock: %i[_1], itblock: %i[it] }.fetch(block.type) { block.argument_list.map(&:name) }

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
