# frozen_string_literal: true

# A person has left. The effective date is their leaving date.
#
# Like every Org Graph event, it holds identity by reference only: no name,
# email or external id.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :person_id UUID of the person
#   @option data [String] :provider who supplied the fact (see {OrgGraph::PersonAggregate::PROVIDERS})
#   @option data [String] :effective_on ISO date the fact took effect
#   @option data [String, nil] :plan_id the plan it was applied from
#   @option data [String, nil] :plan_change_id the plan change it was applied from
#   @option data [String, nil] :marked_by_id person_id of whoever marked it in Espalia, absent when a provider supplied it
#   @option data [String, nil] :marked_by_user_id the account that marked it in Espalia, when it had no person
#   @option data [String, nil] :held_on ISO date of the sync that sent this date early, when it was held ({OrgGraph::Events::LeavingDateHeld})
#
class OrgGraph::Events::PersonLeft < RubyEventStore::Event
end
