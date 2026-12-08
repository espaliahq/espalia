# frozen_string_literal: true

require "json"
require "fileutils"

# Records every database write the test suite makes: its table, columns, the
# projection it ran inside (if any), and the nearest call site in app/ or lib/.
# `bin/rails development:write_catalogue` merges the workers' files and reports
# writes to a projection's tables from outside it. Off unless WRITE_CATALOGUE=1.
module WriteCatalogue
  DIR = Rails.root.join("tmp/write_catalogue")
  WRITE = /\A\s*(INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+"?(\w+)"?/i
  # A quoted string, an assigned column (quoted or bare), a quoted identifier,
  # a parenthesis, a comma, or a keyword that ends a SET clause.
  SET_TOKEN = /'(?:[^']|'')*'|"((?:[^"]|"")+)"\s*=(?!=)|"(?:[^"]|"")*"|(\w+)\s*=(?!=)|\(|\)|,|\b(?:FROM|WHERE|RETURNING)\b/i
  # Written by gems, never by our code.
  INFRASTRUCTURE = /\A(event_store_|solid_|ar_internal_metadata\z|schema_migrations\z)/
  SOURCE_ROOTS = [ Rails.root.join("app").to_s, Rails.root.join("lib").to_s ].freeze
  TEST_ROOT = Rails.root.join("test").to_s

  class << self
    # @return [Boolean] whether this run records writes
    def enabled? = ENV["WRITE_CATALOGUE"] == "1"

    # Clears the last run's files, then records writes until the run ends.
    # Called once, before parallel workers fork.
    # @return [void]
    def install!
      FileUtils.rm_rf(DIR)
      @writes = Hash.new(0)
      @reached = Set.new
      @mutex = Mutex.new
      ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
        record(payload) unless payload[:cached]
      end
      Projections::Registry::REPLAYABLE.each_value { |name| track_projection(name.constantize) }
      track_model_saves
      ActiveSupport::TestCase.parallelize_teardown { |_worker| dump }
      Minitest.after_run { dump }
    end

    # A write a callback makes to another table inside a save is not that save.
    # @return [Boolean] whether a model's own save is making this thread's write to the table
    def model_save?(table) = Thread.current[:write_catalogue_model_save] == table

    # Marks the block's writes to the table as a model's own save.
    # @return [Object] the block's value
    def saving(table)
      outer = Thread.current[:write_catalogue_model_save]
      Thread.current[:write_catalogue_model_save] = table
      yield
    ensure
      Thread.current[:write_catalogue_model_save] = outer
    end

    # @return [String, nil] the projection whose code is running on this thread
    def projection = Thread.current[:write_catalogue_projections]&.last

    # Marks the block's writes as made by the projection.
    # @param projection_name [String]
    # @return [Object] the block's value
    def within(projection_name)
      stack = (Thread.current[:write_catalogue_projections] ||= [])
      stack.push(projection_name)
      yield
    ensure
      stack.pop
    end

    # Writes this process's recorded writes to DIR.
    # @return [void]
    def dump
      FileUtils.mkdir_p(DIR)
      rows, reached = @mutex.synchronize { [ @writes.map { |key, count| key.merge(count:) }, @reached.to_a ] }
      File.write(DIR.join("#{Process.pid}.json"), JSON.generate(rows))
      File.write(DIR.join("#{Process.pid}.reached.json"), JSON.generate(reached))
    end

    private

    def record(payload)
      match = WRITE.match(payload[:sql])
      return unless match
      return if INFRASTRUCTURE.match?(match[2])

      frames = our_frames
      verb = match[1].split.first.downcase
      op = operation(verb, payload[:sql])
      key = { table: match[2], op:, columns: columns(verb, payload[:sql]), updates: conflict_updates(op, payload[:sql]),
              projection:, site: site(frames), saved: model_save?(match[2]) }
      @mutex.synchronize do
        @writes[key] += 1
        @reached.merge(frames.reject { it.path.start_with?(TEST_ROOT) }.map { "#{relative(it.path)}:#{it.lineno}" })
      end
    end

    def operation(verb, sql)
      verb == "insert" && without_literals(sql).match?(/ON CONFLICT[^;]*DO UPDATE/i) ? "upsert" : verb
    end

    # upsert_all writes its values into the SQL as quoted literals, and one may
    # read "DO UPDATE SET".
    def without_literals(sql) = sql.gsub(/'(?:[^']|'')*'/, "''")

    # A SET clause's columns are the names before each top-level "=", so a
    # subquery's WHERE doesn't end the clause.
    def columns(verb, sql)
      case verb
      when "insert" then sql[/\A[^(]*\(([^)]*)\)/, 1].to_s.scan(/\w+/).uniq.sort
      when "update" then set_columns(sql[/\bSET\s+(.*)\z/mi, 1].to_s)
      else []
      end
    end

    # The columns an upsert changes on a row that already exists, which with
    # update_only can be fewer than the columns it inserts.
    def conflict_updates(op, sql)
      op == "upsert" ? set_columns(without_literals(sql)[/\bDO\s+UPDATE\s+SET\s+(.*)\z/mi, 1].to_s) : []
    end

    # Quoted strings and identifiers are skipped whole, so a literal "(" or
    # "WHERE" inside one can't end the clause early. A bare "IS DISTINCT FROM"
    # still ends it, so columns after one are missed; Rails parenthesises it.
    # Only a name that opens the clause or follows a top-level comma is a
    # column, so "CASE WHEN manager_id = 42" in a value is not.
    def set_columns(clause)
      depth = 0
      target = true
      names = []
      clause.scan(SET_TOKEN) do |quoted, bare|
        token = Regexp.last_match[0]
        if token == "(" then depth += 1
        elsif token == ")" then depth -= 1
        elsif depth.zero?
          break if token.match?(/\A(FROM|WHERE|RETURNING)\z/i)

          name = quoted&.gsub('""', '"') || bare
          names << name if name && target
          target = token == ","
        end
      end
      names.uniq.sort
    end

    def our_frames
      caller_locations(4).select { |location| location.path != __FILE__ && location.path.start_with?(TEST_ROOT, *SOURCE_ROOTS) }
    end

    # The nearest frame in our own code. A write a test makes, even from a stub
    # our code calls, records no site, as the test made it.
    def site(frames)
      frame = frames.first
      return if frame.nil? || frame.path.start_with?(TEST_ROOT)

      "#{relative(frame.path)}:#{frame.lineno} #{frame.base_label}"
    end

    def relative(path) = path.delete_prefix("#{Rails.root}/")

    # Marks the row write of a save or create alone, run after the model's
    # callbacks: a raw write a callback makes stays unmarked. Only a save's
    # update or a create reaches these; touch, update_columns, update_all and
    # insert_all don't.
    def track_model_saves
      return if @model_saves_tracked

      @model_saves_tracked = true
      ActiveRecord::Base.prepend(Module.new do
        private

        define_method(:_update_row) do |names, action = "update"|
          action == "update" ? WriteCatalogue.saving(self.class.table_name) { super(names, action) } : super(names, action)
        end
      end)
      ActiveRecord::Base.singleton_class.prepend(Module.new do
        define_method(:_insert_record) { |*args| WriteCatalogue.saving(table_name) { super(*args) } }
      end)
    end

    def track_projection(klass)
      name = klass::PROJECTION_NAME
      klass.prepend(Module.new { define_method(:call) { |event| WriteCatalogue.within(name) { super(event) } } })
      klass.singleton_class.prepend(Module.new do
        define_method(:reset!) { |**options| WriteCatalogue.within(name) { super(**options) } }
        define_method(:fold!) { |**options| WriteCatalogue.within(name) { super(**options) } } if klass.respond_to?(:fold!)
        %i[reset_stream! reset_unbacked!].select { klass.respond_to?(it) }.each do |reset|
          define_method(reset) { |*args, **options, &block| WriteCatalogue.within(name) { super(*args, **options, &block) } }
        end
      end)
    end
  end
end

WriteCatalogue.install! if WriteCatalogue.enabled?
