# frozen_string_literal: true

# An upcoming leaving date ({OrgGraph::Events::UpcomingLeavingDateRecorded}) will not be
# written. Anything else that settles an upcoming date writes an event of its own,
# which clears it.
#
# Like every Org Graph event, it holds identity by reference only.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :person_id UUID of the person
#   @option data [String] :provider who sent the upcoming date
#   @option data [String] :effective_on ISO date it was dropped
#   @option data [String] :left_on ISO date of the leaving it kept
#   @option data [String] :reason "superseded" when a later sync sent another
#     date on or before its day, or one a floor ruled out; "refused" when, on
#     its day, the provider no longer supplied the person's status or a floor
#     ruled the date out; "marked" when someone marked the leaving on the
#     date the stream already held; or "disconnected" when the HRIS account
#     that sent it is no longer the tenant's
#
class OrgGraph::Events::UpcomingLeavingDateDropped < RubyEventStore::Event
end
