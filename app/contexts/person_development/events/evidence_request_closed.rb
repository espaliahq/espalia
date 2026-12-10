# frozen_string_literal: true

# Emitted when a still-pending evidence request closes because the person
# asked was forgotten. Nobody can answer it any more; what the requester
# wrote stays.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :request_id UUID of the request being closed
#   @option data [String] :reason "requestee_forgotten"
#
class PersonDevelopment::Events::EvidenceRequestClosed < RubyEventStore::Event
end
