# frozen_string_literal: true

# One field in an HRIS's catalogue, offered to an admin by name.
#
# A list field's values have ids of their own, so a unit read from one keeps
# its identity through a rename; a text field has only its text.
#
# @!attribute [r] id
#   @return [String] the field's path, as the provider's people API takes it
# @!attribute [r] name
#   @return [String]
# @!attribute [r] kind
#   @return [Symbol] :list or :text
# @!attribute [r] values
#   @return [Array<Hris::Field::Value>] a list field's values; empty for text
# @!attribute [r] category
#   @return [String, nil] the provider's group for the field, such as HiBob's
#     "work"; nil when the provider sent none
# @!attribute [r] field_type
#   @return [String, nil] the provider's own type, such as "list" or "date"
class Hris::Field < Data.define(:id, :name, :kind, :values, :category, :field_type)
  # One value of a list field.
  #
  # @!attribute [r] id
  #   @return [String]
  # @!attribute [r] name
  #   @return [String]
  Value = Data.define(:id, :name)

  KINDS = %i[list text].freeze

  # Only these can feed a level or a fact. An allowlist, so a field in a
  # category the provider adds later, or with none, is refused until named here.
  SELECTABLE_CATEGORIES = %w[work].freeze
  SELECTABLE_FIELD_TYPES = %w[list multi-list hierarchy-list text].freeze

  # Part of the cache key, so a catalogue cached by code with another shape
  # is never read back.
  SHAPE = [ *members, *Value.members ].join(",").freeze

  # @param hash [Hash] as {#to_h} gives it
  # @return [Hris::Field]
  def self.from_h(hash)
    new(**hash.merge(values: hash.fetch(:values).map { Value.new(**it) }))
  end

  # @param id [String]
  # @param name [String]
  # @param kind [Symbol] :list or :text
  # @param values [Array<Hris::Field::Value>]
  # @param category [String, nil]
  # @param field_type [String, nil]
  def initialize(id:, name:, kind:, values: [], category: nil, field_type: nil)
    raise ArgumentError, "unknown field kind: #{kind.inspect}" unless KINDS.include?(kind)

    super(id:, name:, kind:, values: values.freeze, category:, field_type:)
  end

  # @return [Hash] plain data, its values included, safe to cache
  def to_h = super.merge(values: values.map(&:to_h))

  # @return [Boolean]
  def list? = kind == :list

  # @return [Boolean]
  def text? = kind == :text

  # Whether a level or a fact may be read from this field.
  #
  # @return [Boolean]
  def selectable?
    SELECTABLE_CATEGORIES.include?(category) && SELECTABLE_FIELD_TYPES.include?(field_type)
  end
end
