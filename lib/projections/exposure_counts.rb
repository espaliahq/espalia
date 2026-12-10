# frozen_string_literal: true

# Counts, per tenant, the rows each projection owns: what a rebuild of it
# leaves half built while it runs. Also counts the events its replay applies.
# Reads inside a read-only transaction and takes no lock, so it is safe to
# run beside live traffic. It prints counts, ids and timestamps only.
module Projections::ExposureCounts
  # One tenant's share of one projection.
  Row = Data.define(:tenant_id, :rows, :events, :last_event_at)

  # @param names [Array<String>] registered projection names; all by default
  # @return [Hash{String => Hash}] per name: :version, :applied_at, :tables, :tenants
  def self.call(names: Projections::Registry.names)
    ActiveRecord::Base.transaction do
      ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
      names.index_with { report(Projections::Registry.fetch(it)) }
    end
  end

  # @param counts [Hash] as {.call} returns
  # @param io [IO]
  # @return [void]
  def self.render(counts, io: $stdout)
    counts.each do |name, report|
      io.puts "#{name} version=#{report[:version] || 'never'} applied_at=#{report[:applied_at]&.iso8601 || 'never'} " \
              "tables=#{report[:tables].join(',')}"
      report[:tenants].each do |row|
        io.puts "  tenant=#{row.tenant_id} owned_rows=#{row.rows} events=#{row.events} last_event_at=#{row.last_event_at&.iso8601 || 'none'}"
      end
    end
  end

  def self.report(projection_class)
    name = projection_class::PROJECTION_NAME
    stamp = ProjectionVersion.find_by(name:)
    tables = tables_of(name)
    rows = tables.map { rows_by_tenant(it) }.reduce({}) { |sum, counts| sum.merge(counts) { |_, a, b| a + b } }
    events = events_by_tenant(projection_class)
    tenants = (rows.keys | events.keys).sort.map do |tenant_id|
      count, last_at = events.fetch(tenant_id, [ 0, nil ])
      Row.new(tenant_id:, rows: rows.fetch(tenant_id, 0), events: count, last_event_at: last_at)
    end
    { version: stamp&.version, applied_at: stamp&.applied_at, tables:, tenants: }
  end
  private_class_method :report

  def self.tables_of(name)
    YAML.load_file(Rails.root.join("config/write_ownership.yml"))
        .select { |_, entry| entry["owner"] == name }.keys.sort
  end
  private_class_method :tables_of

  def self.rows_by_tenant(table)
    connection = ActiveRecord::Base.connection
    key = if connection.column_exists?(table, :tenant_id) then "tenant_id"
    elsif table == "tenants" then "id"
    else raise ArgumentError, "#{table} has no tenant_id to count by"
    end

    connection.select_rows(
      "SELECT #{key}::text, count(*) FROM #{connection.quote_table_name(table)} GROUP BY #{key}"
    ).to_h { |tenant_id, count| [ tenant_id, count.to_i ] }
  end
  private_class_method :rows_by_tenant

  def self.events_by_tenant(projection_class)
    types = projection_class.handled_events.map(&:name)
    return {} if types.empty?

    sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL, types ])
      SELECT substring(streams.stream FROM '^tenant-([0-9a-f-]{36})/') AS tenant_id,
             count(DISTINCT events.event_id), max(events.created_at)
      FROM event_store_events_in_streams streams
      JOIN event_store_events events ON events.event_id = streams.event_id
      WHERE streams.stream LIKE 'tenant-%' AND events.event_type IN (?)
      GROUP BY 1
    SQL
    ActiveRecord::Base.connection.select_rows(sql).to_h do |tenant_id, count, last_at|
      [ tenant_id, [ count.to_i, last_at && Time.zone.parse(last_at.to_s) ] ]
    end
  end
  private_class_method :events_by_tenant
end
