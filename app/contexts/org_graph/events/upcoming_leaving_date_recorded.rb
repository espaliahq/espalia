# frozen_string_literal: true

# A provider sent a leaver a leaving date after the sync's day. The stream
# keeps the date it holds until that day comes, when
# {OrgGraph::ApplyUpcomingLeavingsJob} writes the upcoming date as a `PersonLeft`.
# A later one replaces it. A return, a marking, a leaving on another date,
# or forgetting the person settles it, and so does a
# {OrgGraph::Events::UpcomingLeavingDateDropped}.
#
# Like every Org Graph event, it holds identity by reference only.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :person_id UUID of the person
#   @option data [String] :provider who sent the date (see {OrgGraph::PersonAggregate::PROVIDERS})
#   @option data [String] :effective_on ISO date of the sync that sent it
#   @option data [String] :left_on ISO date of the leaving it holds, after `effective_on`
#   @option data [String] :connection_digest the keyed digest of the HRIS account
#     the sync ran under ({Tenant#hris_connection_digest}); absent for a date
#     recorded before syncs carried it, or by a provider with no account
#   @option data [String] :upcoming_since ISO date the date first arrived, only
#     when a sync stamps a date recorded without a digest with its account;
#     absent otherwise, when it is `effective_on`
#
class OrgGraph::Events::UpcomingLeavingDateRecorded < RubyEventStore::Event
end
