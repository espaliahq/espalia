# frozen_string_literal: true

# A leaver's leaving date that a provider sent before its day, and the stream
# holds until then. A person has at most one.
#
# Projected from the person streams by {OrgGraph::Projections::UpcomingLeavings},
# and nothing else writes it. The id derives from the person, so a rebuild
# keeps it. Retention reads {OrgLeaver}, never this: an upcoming date changes
# nothing until {OrgGraph::ApplyUpcomingLeavingsJob} writes it.
#
class OrgUpcomingLeaving < ApplicationRecord
  include DeterministicId
  deterministic_id_from :person_id

  acts_as_tenant :tenant

  belongs_to :tenant
  # Optional, so a projection never fails on a row it doesn't own.
  belongs_to :person, optional: true

  # @!method self.due(on)
  #   @param on [Date] the tenant's day
  #   @return [ActiveRecord::Relation] the upcoming dates whose day has come
  scope :due, ->(on) { where(left_on: ..on) }
end
