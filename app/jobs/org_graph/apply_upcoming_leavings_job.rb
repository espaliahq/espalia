# frozen_string_literal: true

# Hourly (config/recurring.yml): writes each leaving date a provider sent
# before its day, once that day has come in the tenant's time zone
# ({OrgGraph::PersonAggregate#apply_upcoming_leaving}). It runs every hour so
# each tenant's dates are written within an hour of its day starting; a run
# that finds nothing due writes nothing. A provider that stops
# returning the person, or sends no date, no longer leaves the old date in
# place ([#943](https://github.com/espaliahq/espalia/issues/943)).
#
# For a tenant whose HRIS sync is off, or that has no HRIS connected, it
# writes nothing: its dates wait, and the first run once the sync is on again
# writes those due. It still drops a due date as refused once its provider no
# longer supplies the person's status. It reads the switch for each person,
# once their stream is locked, so a sync turned off mid-run writes nothing
# after.
#
# It writes nothing for a tenant whose latest sync ran on a release from before
# upcoming dates were recorded, such as one rolled back to, since that sync
# neither replaced nor dropped a date HiBob changed
# ({HrisConfig#upcoming_leavings_current?}). Its dates wait until a sync on
# this release has run.
#
# It finds the dates from `org_upcoming_leavings`, so a tenant is skipped while
# that table, the structure or any projection a leaving writes is rebuilt, and
# while its people cut-over runs. Each person is written under the cut-over's
# lock, so a cut-over that starts mid-run waits for them. A skipped tenant's dates wait
# for the next run, and a date applied late takes the same day it would
# have. Each person is one transaction, and one that fails is reported and
# tried again on the next run. The log holds counts and ids only.
class OrgGraph::ApplyUpcomingLeavingsJob < ApplicationJob
  # Reported, never raised: an upcoming date the job dropped rather than wrote.
  class Refused < StandardError; end

  REFUSED_WHILE_REBUILDING = [
    OrgGraph::Projections::UpcomingLeavings::PROJECTION_NAME, OrgGraph::Projections::Structure::PROJECTION_NAME
  ].freeze

  queue_as :default
  limits_concurrency to: 1, key: "org_graph_apply_upcoming_leavings", duration: 6.hours

  # @return [Hash{String => Hash, Symbol}] tenant id to its counts, or
  #   :skipped_while_sync_off, :skipped_during_cutover, :skipped_until_current_sync,
  #   :skipped_while_rebuilding or :failed
  def perform
    tenant_ids = ActsAsTenant.without_tenant { OrgUpcomingLeaving.distinct.pluck(:tenant_id) }
    AuditMetadata.with(acting_via: :system, correlation_id: job_id) do
      AuditMetadata.wrap_event_store do
        Tenant.where(id: tenant_ids).find_each.to_h { |tenant| [ tenant.id, apply_in(tenant) ] }
      end
    end
  end

  private

  # One tenant's failure must not stop the others.
  def apply_in(tenant)
    return skipped(tenant, :skipped_during_cutover) unless OrgGraph::PeopleCutover.clear_to_hold?(tenant)
    return skipped(tenant, :skipped_until_current_sync) unless tenant.hris_config.upcoming_leavings_current?

    writes = tenant.hris_config.configured?(tenant)
    counts = ActsAsTenant.with_tenant(tenant) do
      ProjectionVersion.unless_rebuilding(*REFUSED_WHILE_REBUILDING) { apply_due(tenant) }
    end
    writes ? counts : skipped(tenant, :skipped_while_sync_off)
  rescue ProjectionVersion::Rebuilding
    skipped(tenant, :skipped_while_rebuilding)
  rescue => e
    Rails.error.report(e, context: { tenant_id: tenant.id, job: self.class.name })
    Rails.logger.error("[OrgGraph::ApplyUpcomingLeavings] tenant=#{tenant.id} failed: #{e.class}")
    :failed
  end

  def apply_due(tenant)
    today = tenant.today
    people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    counts = { applied: 0, refused: 0, disconnected: 0, failed: 0 }
    OrgUpcomingLeaving.due(today).order(:left_on, :person_id).pluck(:person_id).each do |person_id|
      outcome = apply_one(people, tenant, person_id, today)
      counts[outcome] += 1 if outcome
    end
    Rails.logger.info("[OrgGraph::ApplyUpcomingLeavings] tenant=#{tenant.id} " + counts.map { "#{_1}=#{_2}" }.join(" "))
    counts
  end

  def apply_one(people, tenant, person_id, today)
    connected_as = -> { tenant.saved_hris_sync }
    outcome = OrgGraph::PeopleCutover.hold_off(tenant) { people.apply_upcoming_leaving(person_id, today:, connected_as:) }
    if outcome == :refused
      Rails.error.report(Refused.new, handled: true, severity: :warning,
                         context: { tenant_id: tenant.id, person_id:, job: self.class.name })
    end
    outcome
  rescue ProjectionVersion::Rebuilding
    raise
  rescue => e
    Rails.error.report(e, context: { tenant_id: tenant.id, person_id:, job: self.class.name })
    :failed
  end

  def skipped(tenant, reason)
    Rails.logger.info("[OrgGraph::ApplyUpcomingLeavings] tenant=#{tenant.id} #{reason}=1")
    reason
  end
end
