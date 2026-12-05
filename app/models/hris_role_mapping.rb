# frozen_string_literal: true

# A mapping from one or more HRIS job titles to a framework role.
#
# Two modes of operation:
#
# 1. **Title carries level** — set `level_ordinal` directly. The title itself
#    encodes both role and level (e.g. "Senior Software Engineer" → role=E, level=5).
#
# 2. **Title carries role only** — leave `level_ordinal` nil. The adapter will
#    fall back to the person's own level ({OrgGraph::PersonLevels}): the
#    Org Graph's level fact, which the HRIS field configured via
#    `HrisConfig.level_field_id` supplies unless the workspace set another
#    provider.
#
# Both modes can be mixed within a single tenant's `role_mappings` array.
#
# @example Mode 1 (title carries level)
#   HrisRoleMapping.new(
#     hris_titles: ["Senior Software Engineer"],
#     framework_role_code: "E",
#     level_ordinal: 5
#   )
#
# @example Mode 2 (each person's own level)
#   HrisRoleMapping.new(
#     hris_titles: ["Engineering Manager", "Senior Engineering Manager"],
#     framework_role_code: "EM"
#   )
#
class HrisRoleMapping
  include StoreModel::Model

  attribute :hris_titles, default: -> { [] }
  attribute :framework_role_code, :string
  attribute :level_ordinal, :integer

  validates :framework_role_code, presence: true
  validate :hris_titles_not_empty
  validates :level_ordinal, numericality: { only_integer: true, greater_than_or_equal_to: 1, less_than_or_equal_to: 20 }, allow_nil: true

  # The ONE matching rule for HRIS titles: case-insensitive, ends trimmed.
  # Inner punctuation is significant — "Engineering Manager (EM3)" is a
  # different title from "Engineering Manager".
  #
  # @param title [String, nil]
  # @return [String]
  def self.normalize_title(title)
    title.to_s.downcase.strip
  end

  # Returns the list of titles normalized for case-insensitive matching.
  #
  # @return [Array<String>]
  def normalized_hris_titles
    Array(hris_titles).filter_map { |t| self.class.normalize_title(t).presence }
  end

  private

  def hris_titles_not_empty
    return if Array(hris_titles).any? { |t| t.to_s.strip.present? }

    errors.add(:hris_titles, "must contain at least one non-blank title")
  end
end
