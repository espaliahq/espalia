# frozen_string_literal: true

# Cross-stream synchronous handler: when a unit retires, closes each open
# membership in it, in the member's own stream.
#
# - A plain retirement, or a split (several successors), ends each membership
#   on the retirement date. Whoever issued a split has already moved the
#   people they named, so those left are the ones nobody placed. They land in
#   the "in no team" tray; the handler never guesses a successor.
# - A retirement through a succession with one successor (a merge or a
#   replacement) moves each membership to it, so nobody is ended and added
#   again. A member who has left is ended instead. A membership whose provider
#   can't place people in the successor ends, and Espalia places the person
#   there from the succession date
#   ([#1246](https://github.com/espaliahq/espalia/issues/1246)).
#
# RES stamps every event published here with the retirement as its
# causation_id, so each change carries the retirement as its cause.
#
# Each membership already closed that ended after the retirement date ends
# on the retirement date instead, or on its last change if later, and names
# the retirement, so changing the retirement back can lift it.
#
# A membership that began or changed after the retirement date closes on the
# day of that change, since none can close before its last change. The date
# comes from the member's stream: the projection keeps the latest event's
# date, which a backdated change moves earlier.
#
# NEVER replayed on projection rebuild: it dispatches person commands. It is
# subscribed, not registered in `Projections::Registry::REPLAYABLE`.
#
class OrgGraph::SyncHandlers::RetiredUnitMemberships
  # @return [Array<Class>]
  def self.handled_events
    [ OrgGraph::Events::UnitRetired ]
  end

  # The day a member leaves a retiring unit: the retirement's, or the day
  # their membership began or last changed, if later.
  #
  # @param membership [OrgMembership]
  # @param on [Date, String] the retirement date
  # @param repository [OrgGraph::Repository]
  # @return [Date]
  def self.leaving_on(membership, on:, repository:)
    changed_on = repository.load_person(membership.person_id).membership_changed_on(membership.unit_id)
    [ Date.iso8601(on.to_s), membership.member_since, changed_on ].compact.max
  end

  # Refuses, and so rolls the retirement back, while the member list or the
  # history is rebuilt: it reads the members from the one and who left after
  # the retirement from the other.
  #
  # @param event [OrgGraph::Events::UnitRetired]
  # @raise [ProjectionVersion::Rebuilding]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) do
      ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Members::PROJECTION_NAME) do
        ProjectionVersion.unless_rebuilding(OrgGraph::Projections::History::PROJECTION_NAME) do
          ended_later = ended_after(event.data)
          handle(event.data)
          cap(ended_later, event)
        end
      end
    end
  end

  private

  def ended_after(data)
    after = (Date.iso8601(data[:effective_on].to_s) + 1).iso8601
    OrgFactPeriod.current.where(subject_type: OrgGraph::Projections::History::PERSON, fact: "membership", key: data[:unit_id])
                 .where("effective_to > ?", after).distinct.order(:subject_id).pluck(:subject_id)
  end

  def cap(person_ids, event)
    commands = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    person_ids.each do |person_id|
      commands.cap_membership_end(person_id, event.data[:unit_id], on: event.data[:effective_on], capped_by_id: event.event_id,
                                                                    **event.data.slice(:plan_id, :plan_change_id))
    end
  end

  def handle(data)
    successor_ids = Array(data[:successor_ids])
    successor_id = successor_ids.first if successor_ids.one?
    commands = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    repository = OrgGraph::Repository.new

    OrgMembership.where(unit_id: data[:unit_id]).to_a.each do |membership|
      effective_on = self.class.leaving_on(membership, on: data[:effective_on], repository:)
      options = { effective_on: effective_on, **data.slice(:plan_id, :plan_change_id) }

      if successor_id
        commands.move_membership(membership.person_id, data[:unit_id], successor_id,
                                 moved_by_id: data[:retired_by_id], **options)
      else
        commands.end_membership(membership.person_id, data[:unit_id], provider: membership.provider,
                                                                      ended_by_id: data[:retired_by_id], **options)
      end
    end
  end
end
