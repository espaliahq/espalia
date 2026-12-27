# frozen_string_literal: true

# A held leaving date ({OrgGraph::Events::LeavingDateHeld}) will not be
# written. Anything else that settles a hold writes an event of its own,
# which clears it.
#
# Like every Org Graph event, it holds identity by reference only.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :person_id UUID of the person
#   @option data [String] :provider who sent the held date
#   @option data [String] :effective_on ISO date it was dropped
#   @option data [String] :left_on ISO date of the leaving it held
#   @option data [String] :reason "superseded" when a later sync sent another
#     date on or before its day, or "refused" when, on its day, the provider
#     no longer supplied the person's status or a floor ruled the date out
#
class OrgGraph::Events::HeldLeavingDateDropped < RubyEventStore::Event
end
