# frozen_string_literal: true

# Stamps every upcoming leaving date an HRIS sent under the digest its account
# had before a new API token was saved ({Tenant#update_hris!}) with the digest
# the account has now, keeping the day each date first arrived. Queued after
# the save commits. Without it, the hourly job would read such a date as
# another account's and drop it on its day ({OrgGraph::ApplyUpcomingLeavingsJob}).
# Once the tenant has another account than the one it was queued for, it stamps
# nothing, and {OrgGraph::DropDisconnectedUpcomingLeavingsJob} drops them
# instead. One person who fails is reported, and the rest are still stamped.
#
# @example
#   OrgGraph::RestampUpcomingLeavingsJob.perform_later(tenant, "hibob", from, to)
class OrgGraph::RestampUpcomingLeavingsJob < ApplicationJob
  queue_as :default
  # An hour of tries, six times the longest a rebuild waits for its lock.
  RETRY_ATTEMPTS = 60

  retry_on ProjectionVersion::Rebuilding, wait: 1.minute, attempts: RETRY_ATTEMPTS do |job, error|
    tenant, = job.arguments
    Rails.error.report(error, context: { tenant_id: tenant.id, job: job.class.name })
  end

  # @param tenant [Tenant]
  # @param provider [String] the HRIS whose dates to stamp
  # @param from [String] the account's digest before the new token
  # @param to [String] its digest after it
  # @return [Integer] how many it stamped
  # @raise [ProjectionVersion::Rebuilding] while the upcoming dates rebuild
  def perform(tenant, provider, from, to)
    ActsAsTenant.with_tenant(tenant) do
      AuditMetadata.with(acting_via: :system, correlation_id: job_id) do
        AuditMetadata.wrap_event_store do
          ProjectionVersion.unless_rebuilding(OrgGraph::Projections::UpcomingLeavings::PROJECTION_NAME) { restamp_all(tenant, provider, from, to) }
        end
      end
    end
  end

  private

  def restamp_all(tenant, provider, from, to)
    people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    connected_as = -> { tenant.saved_hris_connection }
    OrgUpcomingLeaving.where(provider:).order(:person_id).pluck(:person_id).count do |person_id|
      restamp_one(people, tenant, person_id, from:, to:, connected_as:)
    end
  end

  def restamp_one(people, tenant, person_id, from:, to:, connected_as:)
    OrgGraph::PeopleCutover.hold_off(tenant) do
      people.restamp_upcoming_leaving(person_id, from:, to:, today: tenant.today, connected_as:)
    end
  rescue ProjectionVersion::Rebuilding
    raise
  rescue => e
    Rails.error.report(e, context: { tenant_id: tenant.id, person_id:, job: self.class.name })
    false
  end
end
