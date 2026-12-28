# frozen_string_literal: true

# Records in the Org Graph a person a first sign-in created while a rebuild
# refused it ({TenantUser#ensure_person!}), or a newcomer an HRIS sync saved
# before another account was saved or the HRIS disconnected
# ({Hris::BaseAdapter#record_unrecorded_newcomers}). The sign-in itself went ahead;
# this tries each minute until the rebuild ends. It does nothing for a person
# already recorded, so a sync or a second try that got there first wins, nor
# for a tenant not cut over to the Org Graph. Nothing clears a cut-over today.
#
# @example
#   OrgGraph::RecordSignedInPersonJob.perform_later(tenant, person_id)
class OrgGraph::RecordSignedInPersonJob < ApplicationJob
  queue_as :default
  # An hour of tries, six times the longest a rebuild waits for its lock.
  RETRY_ATTEMPTS = 60

  retry_on ProjectionVersion::Rebuilding, wait: 1.minute, attempts: RETRY_ATTEMPTS do |job, error|
    tenant, person_id = job.arguments
    ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.record_unrecorded_person(person_id:) }
    Rails.error.report(error, context: { tenant_id: tenant.id, person_id:, job: job.class.name })
  end

  # @param tenant [Tenant]
  # @param person_id [String]
  # @param started_on [String, nil] a sync's newcomer's start date, ISO 8601;
  #   one still ahead records them as pending from it
  # @return [void]
  # @raise [ProjectionVersion::Rebuilding] while a table the recording feeds rebuilds
  def perform(tenant, person_id, started_on: nil)
    ActsAsTenant.with_tenant(tenant) do
      OrgGraph::PeopleCutover.hold_off(tenant) do
        record_once(person_id, started_on) if tenant.org_graph_people_projected?
        HrisSyncIssue.remove_unrecorded_person(person_id)
      end
    end
  end

  private

  def record_once(person_id, started_on)
    AuditMetadata.with(acting_via: :system, correlation_id: job_id) do
      AuditMetadata.wrap_event_store do
        ActiveRecord::Base.transaction do
          repository = OrgGraph::Repository.new
          repository.lock_structure(shared: true)
          repository.lock_person(person_id)
          record(person_id, started_on) unless repository.load_person(person_id).recorded?
        end
      end
    end
  end

  def record(person_id, started_on)
    person = Person.find_by(id: person_id, forgotten_at: nil) or return

    facts = OrgGraph::PeopleCutover.row_facts(person)
    facts.merge!(employment_status: "pending", started_on:) if starting_later?(facts, started_on)
    OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).record_person(person.id, **facts)
  end

  def starting_later?(facts, started_on)
    facts[:employment_status] == "employed" && started_on.present? && Date.iso8601(started_on) > facts[:effective_on]
  end
end
