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
# It runs the sweep inline, outside that job's concurrency limit, so it can
# overlap a post-sync sweep of the same tenant; the second reconcile of a
# person finds nothing to do.
class OrgGraph::PersonDevelopmentDailySweepJob < ApplicationJob
  queue_as :default
  limits_concurrency to: 1, key: "org_graph_person_development_daily_sweep", duration: 6.hours

  # @return [Hash{String => Hash, Symbol}] tenant id to the sweep's counts, or
  #   :skipped_during_cutover
  def perform
    Tenant.where.not(person_development_fed_at: nil).find_each.to_h do |tenant|
      [ tenant.id, sweep(tenant) ]
    end
  end

  private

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
