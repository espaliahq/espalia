# frozen_string_literal: true

# Closes memberships left open in retired units, the way
# {OrgGraph::SyncHandlers::RetiredUnitMemberships} closes those a retirement
# finds: a move to the retirement's successor when there is exactly one and
# it is still live, otherwise an end, on the day that handler would choose.
# A membership whose provider can't place people in the successor ends, and
# Espalia places the person there, as the handler's move does
# ([#1246](https://github.com/espaliahq/espalia/issues/1246)).
# Every change goes through the command handler, so the person's stream, the
# history and the projections agree.
#
# Each membership is closed in its own transaction, under the structure's
# shared lock and the person's lock, and rechecked there: one an editor or a
# sync closed meanwhile is skipped. Run twice, the second run closes nothing.
class OrgGraph::StrandedMemberships
  # How many memberships {#close!} ended, moved, found closed already, could
  # not close, or left open: those the member list shows but the person's own
  # history doesn't hold, and those of a forgotten person. Unrecorded ones sit
  # in a unit the structure stream never retired; with no retirement to
  # follow, they stay open too. {#count} still counts both kinds left open.
  Outcome = Data.define(:ended, :moved, :skipped, :failed, :left_open, :unrecorded)

  # @param tenant [Tenant]
  def initialize(tenant)
    @tenant = tenant
  end

  # @return [Integer] how many open memberships sit in retired units
  # @raise [ProjectionVersion::Rebuilding] while the member list or the structure is rebuilt
  def count = within_tenant { unless_rebuilding { stranded.count } }

  # @return [Outcome]
  # @raise [ProjectionVersion::Rebuilding] while the member list or the structure is rebuilt
  def close!
    tally = Hash.new(0)
    within_tenant do
      unless_rebuilding do
        stranded.pluck(:person_id, :unit_id).each { |person_id, unit_id| tally[close_one(person_id, unit_id)] += 1 }
      end
    end
    Outcome.new(**Outcome.members.index_with { tally[it] })
  end

  private

  def within_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def unless_rebuilding(&)
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Members::PROJECTION_NAME,
                                        OrgGraph::Projections::Structure::PROJECTION_NAME, &)
  end

  def stranded = OrgMembership.joins(:unit).merge(OrgUnit.where.not(retired_on: nil))

  def close_one(person_id, unit_id)
    ActiveRecord::Base.transaction(requires_new: true) do
      repository.lock_structure(shared: true)
      repository.lock_person(person_id)
      ActiveRecord::Base.uncached { close_held(person_id, unit_id) }
    end
  rescue => e
    Rails.error.report(e, handled: true, context: { tenant_id: @tenant.id })
    :failed
  end

  def close_held(person_id, unit_id)
    membership = OrgMembership.find_by(person_id:, unit_id:)
    unit = OrgUnit.find_by(id: unit_id)
    person = repository.load_person(person_id)
    return :skipped unless membership && unit&.retired?
    return :left_open if person.forgotten? || !person.membership_provider(unit_id)

    retired = retirement(unit_id) or return :unrecorded
    data = retired.data
    commands = commands_for(retired)
    options = { effective_on: OrgGraph::SyncHandlers::RetiredUnitMemberships.leaving_on(membership, on: unit.retired_on, repository:),
                **data.slice(:plan_id, :plan_change_id) }
    successor_id = live_successor_id(data)
    if successor_id && moved?(commands, person_id, unit_id, successor_id, moved_by_id: data[:retired_by_id], **options)
      # A move can end the membership and place nobody: a leaver's, one whose
      # successor already holds them, or one Espalia couldn't place there.
      placed?(person, person_id, successor_id) ? :moved : :ended
    else
      commands.end_membership(person_id, unit_id, provider: person.membership_provider(unit_id), ended_by_id: data[:retired_by_id], **options)
      :ended
    end
  end

  def placed?(before, person_id, successor_id)
    !before.membership_provider(successor_id) && repository.load_person(person_id).membership_provider(successor_id)
  end

  # A successor another provider supplies refuses the move of a membership
  # Espalia holds. The membership then ends, as it would in a retirement with
  # no successor.
  def moved?(commands, person_id, unit_id, successor_id, **options)
    ActiveRecord::Base.transaction(requires_new: true) { commands.move_membership(person_id, unit_id, successor_id, **options) }
    true
  rescue OrgGraph::ProviderRefused
    false
  end

  # The successor the retirement named, as the handler reads it, when it
  # named exactly one and that one is still live.
  def live_successor_id(data)
    successor_ids = Array(data[:successor_ids])
    successor_ids.first if successor_ids.one? && OrgUnit.live.exists?(id: successor_ids.first)
  end

  # Each change shares the retirement's correlation id, as the handler's do.
  def commands_for(retired)
    cause_id = retired.metadata[:correlation_id] || retired.event_id
    OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id:, repository:)
  end

  # Read under the structure's lock, so a retirement recorded during the run
  # is seen.
  def retirement(unit_id)
    Rails.configuration.event_store.read
         .stream(EventStreamNaming.org_structure_stream(tenant: @tenant))
         .of_type([ OrgGraph::Events::UnitRetired ]).backward.to_a
         .find { it.data[:unit_id].to_s == unit_id.to_s }
  end

  def repository = @repository ||= OrgGraph::Repository.new
end
