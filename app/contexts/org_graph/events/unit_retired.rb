# frozen_string_literal: true

# A unit stopped existing. Its id is never reused, and its history stays.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :unit_id
#   @option data [String] :provider who supplied the change
#   @option data [String] :effective_on ISO 8601 date the unit ended
#   @option data [String, nil] :retired_by_id person_id of the actor
#   @option data [String, nil] :plan_id the plan it was applied from
#   @option data [String, nil] :plan_change_id the plan change it was applied from
#   @option data [String, nil] :succession_id the succession it was retired
#     through, if any, so a membership handler can move its members to a
#     successor instead of ending them
#   @option data [Array<String>, nil] :successor_ids the units that carry on from it
#   @option data [String, nil] :withdrawal_id the withdrawal of the unit's own
#     structure it made just before itself, or nil when it had none. Absent
#     from retirements written before it was recorded.
#   @option data [String] :changed_back_id the {UnitCreated} it changes back;
#     absent from an ordinary retirement
#
class OrgGraph::Events::UnitRetired < RubyEventStore::Event
end
