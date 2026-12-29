# frozen_string_literal: true

# A retirement changed back: the unit exists again from its retirement date,
# with the same id, parent, type and owners, so it reads as never retired.
# Only a change back writes it.
#
# @!attribute [r] data
#   @return [Hash] event data
#   @option data [String] :unit_id
#   @option data [String] :provider who supplies the unit
#   @option data [String] :effective_on ISO 8601 date the retirement had
#   @option data [String, nil] :reinstated_by_id person_id of the actor
#   @option data [String] :changed_back_id the {UnitRetired} it changes back
#   @option data [Integer] :ends_kept how many ends the retirement held back
#     stayed where they were; absent when none did
#   @option data [Array<String>] :kept_cap_ids the {MembershipEndMoved} caps in
#     the retirement's own cause whose ends stayed; absent when none did
#   @option data [Array<String>] :superseded_cap_ids the {MembershipEndMoved}
#     caps in the retirement's own cause that a leaving correction replaced
#     with a cap of its own; absent when none was
#   @option data [Array<String>] :left_out_ids person_ids of the people the
#     retirement took out who weren't employed on every day since, whose
#     memberships stayed ended; absent when none was
#   @option data [Array<String>] :left_out_end_ids the {MembershipEnded}
#     events that ended those memberships, settled with the retirement;
#     present with :left_out_ids
#   @option data [Boolean] :returned_none true when that left the unit with
#     none of the members it lost; absent otherwise
#
class OrgGraph::Events::UnitReinstated < RubyEventStore::Event
end
