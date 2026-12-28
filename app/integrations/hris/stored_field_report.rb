# frozen_string_literal: true

# Which HRIS fields a tenant has stored for a level or a fact to read from,
# and whether {Hris::Field#selectable?} would take each one, checked against
# the catalogue read fresh from the HRIS. It also counts the catalogue's
# fields by category and type. It reads no one's values and writes nothing,
# the cache included, so it can be run against a live installation before a
# rule change ships.
class Hris::StoredFieldReport
  # @!attribute [r] source
  #   @return [String] where the field id is stored, such as "fact cost_centre.cost_centre"
  # @!attribute [r] field_id
  #   @return [String]
  # @!attribute [r] field
  #   @return [Hris::Field, nil] nil when the catalogue doesn't hold it
  Row = Data.define(:source, :field_id, :field) do
    # @return [Boolean]
    def selectable? = field&.selectable? || false
  end

  # The fields a tenant has stored for a provider, as [source, field id] pairs.
  # It needs no adapter, so it can count a disconnected tenant's fields.
  #
  # @param tenant [Tenant]
  # @param provider [String, nil]
  # @return [Array<Array(String, String)>]
  def self.stored(tenant, provider)
    return [] if provider.blank?

    ActsAsTenant.with_tenant(tenant) do
      level_field = [ [ "integrations level_field", tenant.hris_config.level_field_id ] ]
      facts = OrgFactProvider.where(provider:).order(:fact).flat_map do |row|
        row.fields.sort.map { |part, path| [ "fact #{row.fact}.#{part}", path ] }
      end
      levels = OrgTaxonomyLevel.where(provider:).where.not(provider_field: nil).order(:id)
        .map { [ "level #{it.id}", it.provider_field ] }
      (level_field + facts + levels).select { |_, field_id| field_id.present? }
    end
  end

  # @param tenant [Tenant]
  # @param adapter [Hris::BaseAdapter]
  def initialize(tenant, adapter: Hris::BaseAdapter.for(tenant))
    @tenant = tenant
    @adapter = adapter
  end

  # @return [Array<Row>]
  def rows
    by_id = catalogue.index_by(&:id)
    stored.map { |source, field_id| Row.new(source:, field_id:, field: by_id[adapter.catalogue_id(field_id)]) }
  end

  # @return [Hash{Array(String, String) => Integer}] keyed by [category, type]
  def catalogue_counts
    catalogue.group_by { [ it.category.to_s, it.field_type.to_s ] }.transform_values(&:size).sort.to_h
  end

  # @return [Array<String>] one line per stored field, then one per category and type
  def lines
    rows.map { |row| "stored #{row.source} #{row.field_id} #{describe(row)}" } +
      catalogue_counts.map { |(category, type), count| "catalogue category=#{category.presence || "-"} type=#{type.presence || "-"} fields=#{count}" }
  end

  private

  attr_reader :tenant, :adapter

  def catalogue
    @catalogue ||= adapter.fetch_field_catalogue
  end

  def stored = self.class.stored(tenant, adapter.provider_name)

  def describe(row)
    return "category=- type=- selectable=no (not in the catalogue)" unless row.field

    "category=#{row.field.category || "-"} type=#{row.field.field_type || "-"} selectable=#{row.selectable? ? "yes" : "no"}"
  end
end
