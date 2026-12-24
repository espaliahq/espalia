# frozen_string_literal: true

# The last day of a membership that already ended moves to another day, as
# when the leaving that ended it is corrected or its unit retires before it.
# The membership stays ended.
#
# Like every Org Graph event, it holds identity by reference only: no name,
# email or external id.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :person_id UUID of the person
#   @option data [String] :unit_id UUID of the unit
#   @option data [String] :provider who supplied the fact (see {OrgGraph::PersonAggregate::PROVIDERS})
#   @option data [String] :effective_on ISO date of the new last day
#   @option data [String] :was_on ISO date of the last day it moves from
#   @option data [String, nil] :period_entered_by id of the MembershipSet or MembershipMoved that began the
#     period whose end moves; when absent, as in events written before it, the period is the one ending on was_on
#   @option data [String, nil] :plan_id the plan it was applied from
#   @option data [String, nil] :plan_change_id the plan change it was applied from
#   @option data [String, nil] :capped_by_id the UnitRetired event that holds the end back, when it does
#   @option data [String, nil] :uncapped_on ISO date the end would stand on without that retirement
#   @option data [String, nil] :changed_back_id the capped end this lifts, when changing the retirement back
#
class OrgGraph::Events::MembershipEndMoved < RubyEventStore::Event
end
