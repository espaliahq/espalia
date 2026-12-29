# frozen_string_literal: true

# A person who had left is employed again. The effective date is their return date.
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
#   @option data [String, nil] :acting_account_id the membership that account acted through, when it had one
#   @option data [Boolean, nil] :as_platform_admin true when that account marked it as a platform admin, with no membership here
#   @option data [String, nil] :replaces_return the PersonReturned it replaces, for someone already back; absent on a return from a leaving
#
class OrgGraph::Events::PersonReturned < RubyEventStore::Event
end
