# frozen_string_literal: true

# Typed configuration for HRIS integration stored in Tenant.hris_config JSONB.
#
# Contains non-sensitive settings: provider selection, field mappings,
# role/level mappings, sync toggles, and timestamps. Credentials are stored
# separately in the encrypted `hris_credentials` column.
#
# @example
#   tenant.hris_config.provider        # => "hibob"
#   tenant.hris_config.sync_enabled?   # => true
#   tenant.hris_config.configured?(tenant) # => true
#
class HrisConfig
  include StoreModel::Model

  # Only providers Hris::BaseAdapter.for can dispatch to: a provider
  # listed here but not there would save fine and then crash every sync.
  # A new provider joins this list, PROVIDER_LABELS and that factory together.
  PROVIDERS = %w[hibob].freeze

  # Display names for {PROVIDERS}, the one place a provider is spelled for
  # people. Views read it through {.provider_label}.
  PROVIDER_LABELS = { "hibob" => "HiBob" }.freeze

  # @param provider [String, nil]
  # @return [String] the provider's display name
  def self.provider_label(provider)
    return "Not configured" if provider.blank?
    return "Espalia" if provider == OrgGraph::StructureAggregate::ESPALIA

    PROVIDER_LABELS[provider] || provider.humanize
  end

  attribute :provider, :string
  attribute :field_mappings, HrisFieldMapping.to_array_type, default: -> { [] }
  attribute :role_mappings, HrisRoleMapping.to_array_type, default: -> { [] }
  attribute :level_field_id, :string
  attribute :sync_enabled, :boolean, default: false
  attribute :last_synced_at, :datetime
  # Set with {#last_synced_at} by every sync on a release that records
  # upcoming leaving dates. A release from before
  # [#1143](https://github.com/espaliahq/espalia/issues/1143) moves
  # last_synced_at alone, so this falling behind it marks a sync that left
  # those dates unrefreshed.
  attribute :upcoming_leavings_synced_at, :datetime
  # Why the last attempt at a first sync stopped without writing anyone, and
  # when, for the HRIS page. A sync that finishes clears both.
  attribute :first_sync_stopped, :string
  attribute :first_sync_stopped_at, :datetime
  # Legacy digests ({Tenant::HrisConnection#legacy_digest}) a new API token
  # replaced, by the account digest they belong to, so what releases before
  # this one recorded still names the account until it is restamped.
  attribute :replaced_legacy_digests, default: -> { {} }

  # {#first_sync_stopped}: a cut-over refused, the sync waited out its
  # retries, the HRIS refused its key, or it ended on any other error.
  FIRST_SYNC_STOPS = %w[refused waited key_refused failed].freeze

  validates :provider, inclusion: { in: PROVIDERS }, allow_blank: true
  validates :first_sync_stopped, inclusion: { in: FIRST_SYNC_STOPS }, allow_nil: true
  validate :role_mappings_have_unique_titles

  # Returns whether this HRIS config is fully configured and ready to sync.
  #
  # Checks that a provider is set, sync is enabled, and the parent tenant
  # has credentials stored in the encrypted column.
  #
  # @param tenant [Tenant] the parent tenant to check credentials on
  # @return [Boolean]
  def configured?(tenant)
    provider.present? &&
      sync_enabled? &&
      tenant.hris_secrets.complete?
  end

  # Whether the latest sync ran on a release that records upcoming leaving
  # dates, so the dates the Org Graph holds are as current as that sync. A
  # tenant that never synced has nothing to fall behind.
  #
  # @return [Boolean]
  def upcoming_leavings_current?
    return true if last_synced_at.nil?

    upcoming_leavings_synced_at.present? && upcoming_leavings_synced_at >= last_synced_at
  end

  # Whether Espalia can talk to the HRIS: a provider it knows, with its
  # credentials stored. Unlike {#configured?}, the sync need not be on.
  #
  # @param tenant [Tenant] the parent tenant to check credentials on
  # @return [Boolean]
  def connected?(tenant)
    PROVIDERS.include?(provider) && tenant.hris_secrets.complete?
  end

  # The mapping a title resolves to, or nil when no mapping lists it.
  #
  # @param title [String, nil]
  # @return [HrisRoleMapping, nil]
  def mapping_for(title)
    title_lookup[HrisRoleMapping.normalize_title(title)]
  end

  # Normalized title → mapping, for resolving many people in one pass.
  #
  # @return [Hash{String => HrisRoleMapping}]
  def title_lookup
    Array(role_mappings).each_with_object({}) do |mapping, lookup|
      mapping.normalized_hris_titles.each { |title| lookup[title] = mapping }
    end
  end

  # Maps one HRIS title to a framework role, taking it out of whichever
  # mapping held it before.
  #
  # Titles are grouped by (role code, level ordinal) on write, so the stored
  # shape stays the one the sync has always read, and a title can never sit
  # in two mappings at once.
  #
  # @param title [String]
  # @param framework_role_code [String]
  # @param level_ordinal [Integer, nil] nil reads each person's Org Graph
  #   level fact (see {OrgGraph::PersonLevels})
  # @return [Array<HrisRoleMapping>] the new role_mappings
  def map_title(title, framework_role_code:, level_ordinal: nil)
    title = title.to_s.strip
    mappings = mappings_without(title)
    group = mappings.find do |mapping|
      mapping.framework_role_code == framework_role_code && mapping.level_ordinal == level_ordinal
    end

    if group
      group.hris_titles = Array(group.hris_titles) + [ title ]
    else
      mappings << HrisRoleMapping.new(
        hris_titles: [ title ], framework_role_code: framework_role_code, level_ordinal: level_ordinal
      )
    end
    self.role_mappings = mappings
  end

  # Removes one HRIS title, dropping a mapping it leaves empty.
  #
  # @param title [String]
  # @return [Array<HrisRoleMapping>] the new role_mappings
  def unmap_title(title)
    self.role_mappings = mappings_without(title)
  end

  private

  # Fresh copies of every mapping with `title` removed, empty ones dropped.
  def mappings_without(title)
    normalized = HrisRoleMapping.normalize_title(title)

    Array(role_mappings).filter_map do |mapping|
      kept = Array(mapping.hris_titles).reject { |t| HrisRoleMapping.normalize_title(t) == normalized }
      next if kept.empty?

      HrisRoleMapping.new(
        hris_titles: kept,
        framework_role_code: mapping.framework_role_code,
        level_ordinal: mapping.level_ordinal
      )
    end
  end

  # Ensures no two role_mappings entries share a normalized HRIS title.
  def role_mappings_have_unique_titles
    seen = {}
    Array(role_mappings).each_with_index do |mapping, idx|
      mapping.normalized_hris_titles.each do |title|
        if seen.key?(title)
          errors.add(:role_mappings, "title '#{title}' appears in multiple mappings (entries #{seen[title]} and #{idx})")
        else
          seen[title] = idx
        end
      end
    end
  end
end
