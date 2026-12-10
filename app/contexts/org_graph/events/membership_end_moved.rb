# frozen_string_literal: true

# The last day of a membership that already ended moves to another day, as
# when the leaving that ended it is corrected. The membership stays ended.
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
#   @option data [String, nil] :plan_id the plan it was applied from
#   @option data [String, nil] :plan_change_id the plan change it was applied from
#
class OrgGraph::Events::MembershipEndMoved < RubyEventStore::Event
end
