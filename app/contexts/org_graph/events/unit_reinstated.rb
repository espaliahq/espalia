# frozen_string_literal: true

# A retirement changed back: the unit exists again from its retirement date,
# with the same id, parent, type and owners, so it reads as never retired.
# Only a change back writes it.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :unit_id
#   @option data [String] :provider who supplies the unit
#   @option data [String] :effective_on ISO 8601 date the retirement had
#   @option data [String, nil] :reinstated_by_id person_id of the actor
#   @option data [String] :changed_back_id the {UnitRetired} it changes back
#
class OrgGraph::Events::UnitReinstated < RubyEventStore::Event
end
