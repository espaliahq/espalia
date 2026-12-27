# frozen_string_literal: true

# A provider sent a leaver a leaving date after the sync's day. The stream
# keeps the date it holds until that day comes, when
# {OrgGraph::ApplyHeldLeavingsJob} writes the held date as a `PersonLeft`.
# A later hold replaces it. A return, a marking, a leaving on another date,
# or forgetting the person settles it, and so does a
# {OrgGraph::Events::HeldLeavingDateDropped}.
#
# Like every Org Graph event, it holds identity by reference only.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :person_id UUID of the person
#   @option data [String] :provider who sent the date (see {OrgGraph::PersonAggregate::PROVIDERS})
#   @option data [String] :effective_on ISO date of the sync that sent it
#   @option data [String] :left_on ISO date of the leaving it holds, after `effective_on`
#
class OrgGraph::Events::LeavingDateHeld < RubyEventStore::Event
end
