# frozen_string_literal: true

# Which way an admin can change where a top-structure unit type is read
# from. The levels panel and the handover panel both draw from these, and an
# editor's row says an admin chooses exactly where one of them applies.
module Views::Tenant::OrgGraph::Settings::SourceChoice
  ESPALIA = OrgGraph::StructureAggregate::ESPALIA

  module_function

  # @param hris [Hash] provider, label and connected, as Operations::OrgGraph::Sources reads them
  # @param level [Hash] provider and live_units, as Operations::OrgGraph::Sources reads them
  # @return [Boolean] whether an empty type gets a field picker
  def field_picker?(hris, level) = hris[:connected] && level[:live_units].zero?

  # @param level [Hash]
  # @return [Boolean] whether an empty type read from an HRIS can be held in Espalia again
  def hand_back?(level) = level[:live_units].zero? && level[:provider] != ESPALIA

  # @param hris [Hash]
  # @param level [Hash]
  # @return [Boolean] whether a type that holds units shows in the handover panel
  def handover?(hris, level) = level[:live_units].positive? && (hris[:connected] || level[:provider] != ESPALIA)

  # @param hris [Hash]
  # @param level [Hash]
  # @return [Boolean] whether an admin sees any of the three for this type
  def any?(hris, level) = field_picker?(hris, level) || hand_back?(level) || handover?(hris, level)
end
