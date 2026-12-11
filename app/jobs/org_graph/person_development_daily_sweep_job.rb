# frozen_string_literal: true

# Daily (config/recurring.yml): runs {OrgGraph::PersonDevelopmentSweepJob} in
# every fed tenant, with or without an HRIS, so a reporting manager whose
# change takes effect today is recorded as the rater without waiting for a
# sync. A tenant whose cut-over is running is skipped until the next run.
#
# The guard is the sweep's own per-person hold (PersonDevelopmentSweepJob#sweep
# holds PeopleCutover.hold_off and re-checks the tenant is fed under it), so a
# cut-over that starts after the probe only makes the next person wait.
# {PeopleCutover.clear_to_hold?} is a courtesy skip, not the guard.
#
# It also tries again to record each person a first sign-in created whose
# recording gave up during a rebuild (the open +unrecorded_person+ issues);
# the issue closes once {OrgGraph::RecordSignedInPersonJob} records them, or
# on the next try in a tenant not cut over, which nothing makes so today.
#
# It runs the sweep inline, outside that job's concurrency limit, so it can
# overlap a post-sync sweep of the same tenant; the second reconcile of a
# person finds nothing to do.
class OrgGraph::PersonDevelopmentDailySweepJob < ApplicationJob
  queue_as :default
  limits_concurrency to: 1, key: "org_graph_person_development_daily_sweep", duration: 6.hours

  # @return [Hash{String => Hash, Symbol}] tenant id to the sweep's counts, or
  #   :skipped_during_cutover
  def perform
    record_unrecorded_people
    Tenant.where.not(person_development_fed_at: nil).find_each.to_h do |tenant|
      [ tenant.id, sweep(tenant) ]
    end
  end

  private

  # Like a tenant's sweep, a failure here must not stop the sweeps.
  def record_unrecorded_people
    issues = ActsAsTenant.without_tenant { HrisSyncIssue.where(kind: "unrecorded_person").includes(:tenant).to_a }
    retried = issues.count { retry_recording(it) }
    Rails.logger.info("[OrgGraph::PersonDevelopmentSweep] unrecorded_people_retried=#{retried}") if issues.any?
  rescue => e
    Rails.error.report(e, context: { job: self.class.name })
  end

  def retry_recording(issue)
    OrgGraph::RecordSignedInPersonJob.perform_later(issue.tenant, issue.person_id)
  rescue => e
    Rails.error.report(e, context: { tenant_id: issue.tenant_id, person_id: issue.person_id, job: self.class.name })
    false
  end

  # One tenant's failure must not stop the others; the next run takes it up.
  def sweep(tenant)
    unless OrgGraph::PeopleCutover.clear_to_hold?(tenant)
      Rails.logger.info("[OrgGraph::PersonDevelopmentSweep] tenant=#{tenant.id} skipped_during_cutover=1")
      return :skipped_during_cutover
    end

    OrgGraph::PersonDevelopmentSweepJob.perform_now(tenant, correlation_id: job_id, acting_via: :system)
  rescue => e
    Rails.error.report(e, context: { tenant_id: tenant.id, job: self.class.name })
    Rails.logger.error("[OrgGraph::PersonDevelopmentSweep] tenant=#{tenant.id} failed: #{e.class}")
    :failed
  end
end
