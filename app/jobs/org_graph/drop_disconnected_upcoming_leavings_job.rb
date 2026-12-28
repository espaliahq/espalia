# frozen_string_literal: true

# Drops every upcoming leaving date an HRIS sent once that HRIS is
# disconnected or another account is saved ({Tenant#update_hris!},
# {Tenant#disconnect_hris!}), with reason `disconnected`. Queued after the
# save commits. A date the current account sent stays, so a sync under the
# new account that got there first keeps what it recorded, and a second run
# finds nothing left to drop. Until this runs, the hourly job writes no date
# that carries an account: it skips a tenant with no HRIS connected, and drops
# a date another account sent ({OrgGraph::ApplyUpcomingLeavingsJob}). A date
# recorded before dates carried an account counts as the current account's
# there, so only this job drops it. One person who fails is reported, and the
# rest still drop.
#
# @example
#   OrgGraph::DropDisconnectedUpcomingLeavingsJob.perform_later(tenant, "hibob")
class OrgGraph::DropDisconnectedUpcomingLeavingsJob < ApplicationJob
  queue_as :default
  # An hour of tries, six times the longest a rebuild waits for its lock.
  RETRY_ATTEMPTS = 60

  retry_on ProjectionVersion::Rebuilding, wait: 1.minute, attempts: RETRY_ATTEMPTS do |job, error|
    tenant, = job.arguments
    Rails.error.report(error, context: { tenant_id: tenant.id, job: job.class.name })
  end

  # @param tenant [Tenant]
  # @param provider [String] the HRIS whose dates to drop
  # @return [Integer] how many it dropped
  # @raise [ProjectionVersion::Rebuilding] while the upcoming dates rebuild
  def perform(tenant, provider)
    ActsAsTenant.with_tenant(tenant) do
      AuditMetadata.with(acting_via: :system, correlation_id: job_id) do
        AuditMetadata.wrap_event_store do
          ProjectionVersion.unless_rebuilding(OrgGraph::Projections::UpcomingLeavings::PROJECTION_NAME) { drop_all(tenant, provider) }
        end
      end
    end
  end

  private

  def drop_all(tenant, provider)
    people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    connection_digest = tenant.hris_connection_digest
    OrgUpcomingLeaving.where(provider:).order(:person_id).pluck(:person_id).count do |person_id|
      drop_one(people, tenant, person_id, provider:, connection_digest:)
    end
  end

  def drop_one(people, tenant, person_id, provider:, connection_digest:)
    OrgGraph::PeopleCutover.hold_off(tenant) do
      people.drop_disconnected_upcoming_leaving(person_id, provider:, today: tenant.today, connection_digest:)
    end
  rescue ProjectionVersion::Rebuilding
    raise
  rescue => e
    Rails.error.report(e, context: { tenant_id: tenant.id, person_id:, job: self.class.name })
    false
  end
end
