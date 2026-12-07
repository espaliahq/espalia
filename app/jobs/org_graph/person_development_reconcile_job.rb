# frozen_string_literal: true

# Reconciles one person's Person Development stream from the Org Graph, once
# a projection rebuild refused {OrgGraph::SyncHandlers::PersonDevelopmentFeed}
# the chance to. It tries again each minute until the rebuild ends, so the
# change reaches the stream without waiting for the daily sweep.
#
# @example
#   OrgGraph::PersonDevelopmentReconcileJob.perform_later(tenant, person_id)
class OrgGraph::PersonDevelopmentReconcileJob < ApplicationJob
  queue_as :default
  retry_on ProjectionVersion::Rebuilding, wait: 1.minute, attempts: :unlimited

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
