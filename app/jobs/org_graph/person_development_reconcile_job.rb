# frozen_string_literal: true

# Reconciles one person's Person Development stream from the Org Graph, once
# a projection rebuild refused {OrgGraph::SyncHandlers::PersonDevelopmentFeed}
# the chance to. It tries again each minute while the rebuild runs, so the
# change reaches the stream without waiting for the daily sweep.
#
# @example
#   OrgGraph::PersonDevelopmentReconcileJob.perform_later(tenant, person_id)
class OrgGraph::PersonDevelopmentReconcileJob < ApplicationJob
  queue_as :default
  # An hour of tries, six times the longest a rebuild waits for its lock.
  # A rebuild stuck past that is reported, and the daily sweep reconciles
  # the person anyway.
  RETRY_ATTEMPTS = 60

  retry_on ProjectionVersion::Rebuilding, wait: 1.minute, attempts: RETRY_ATTEMPTS do |job, error|
    tenant, person_id = job.arguments
    Rails.error.report(error, context: { tenant_id: tenant.id, person_id:, job: job.class.name })
    Rails.logger.error("[OrgGraph::PersonDevelopmentReconcile] tenant=#{tenant.id} person=#{person_id} " \
                       "gave up after #{RETRY_ATTEMPTS} tries during a rebuild; the daily sweep takes it up")
  end

  # @param tenant [Tenant]
  # @param person_id [String]
  # @param correlation_id [String, nil] the write whose reconcile was refused
  # @return [Array<Symbol>] the changes made
  def perform(tenant, person_id, correlation_id: nil)
    ActsAsTenant.with_tenant(tenant) do
      AuditMetadata.with(acting_via: :system, correlation_id: correlation_id || job_id) do
        AuditMetadata.wrap_event_store do
          OrgGraph::PeopleCutover.hold_off(tenant) do
            next [] unless tenant.person_development_fed?

            ActiveRecord::Base.transaction do
              OrgGraph::Repository.new.lock_person(person_id)
              OrgGraph::PersonDevelopmentFeed.new(tenant).reconcile(person_id)
            end
          end
        end
      end
    end
  end
end
