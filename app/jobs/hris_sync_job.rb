# frozen_string_literal: true

# Background job that syncs employee data from a tenant's configured HRIS provider.
#
# Enqueued on a schedule (via HrisSyncAllTenantsJob) or triggered manually.
# Each execution is scoped to a single tenant. The job is idempotent.
#
# @example
#   HrisSyncJob.perform_later(tenant)
#
class HrisSyncJob < ApplicationJob
  # The sets naming titles the sync could not assign, in the order logged.
  SKIP_KEYS = %i[unmapped_titles missing_roles missing_levels missing_ordinals].freeze

  queue_as :default
  # Sync now pressed during a scheduled run would race it to record each new person.
  limits_concurrency to: 1, key: ->(tenant) { tenant.id }, duration: 1.hour

  # Declared before the handlers below, which take precedence over it.
  rescue_from StandardError do |error|
    self.class.note_first_sync_failed(arguments.first)
    raise error
  end

  retry_on Hris::Hibob::Errors::RateLimitError, wait: :polynomially_longer, attempts: 5 do |job, error|
    note_first_sync_failed(job.arguments.first)
    raise error
  end
  retry_on Hris::Hibob::Errors::ApiError, wait: :polynomially_longer, attempts: 3 do |job, error|
    note_first_sync_failed(job.arguments.first)
    raise error
  end
  # A first sync waits out a rebuild or another job holding off its cut-over.
  retry_on Hris::SyncDeferred, wait: 10.minutes, attempts: 6 do |job, error|
    tenant = job.arguments.first.reload
    tenant.note_hris_first_sync_stopped!("waited") if tenant.hris_first_sync?
    Rails.logger.error("[HrisSyncJob] Sync stopped waiting for tenant #{tenant.id}: #{ErrorReportLog.describe(error)}")
  end

  discard_on Hris::Hibob::Errors::AuthenticationError do |job, error|
    note_first_sync_failed(job.arguments.first, reason: "key_refused")
    Rails.logger.error("[HrisSyncJob] Auth failed for tenant #{job.arguments.first.id}: #{ErrorReportLog.describe(error)}")
  end

  discard_on Hris::SyncRefused do |job, error|
    tenant = job.arguments.first.reload
    tenant.note_hris_first_sync_stopped!("refused") if tenant.hris_first_sync?
    Rails.logger.error("[HrisSyncJob] Sync refused for tenant #{tenant.id}: follow #{error.runbooks.join(', then ')}; #{ErrorReportLog.describe(error)}")
  end

  # Notes for the HRIS page that a first sync ended on an error, while the
  # tenant's first sync is still to come. A note that fails is reported, so
  # the caller still raises the sync's own error.
  #
  # @param tenant [Tenant]
  # @param reason [String] one of {HrisConfig::FIRST_SYNC_STOPS}
  # @return [void]
  def self.note_first_sync_failed(tenant, reason: "failed")
    tenant = tenant.reload
    tenant.note_hris_first_sync_stopped!(reason) if tenant.hris_first_sync?
  rescue => e
    Rails.error.report(e, handled: true)
  end

  # @param tenant [Tenant] the tenant to sync
  def perform(tenant)
    return unless tenant.hris_config.configured?(tenant)

    adapter = Hris::BaseAdapter.for(tenant, correlation_id: job_id)
    result = adapter.sync_people

    Rails.logger.info(
      "[HrisSyncJob] Sync complete for tenant #{tenant.id}: " \
      "created=#{result[:created]} updated=#{result[:updated]} " \
      "deactivated=#{result[:deactivated]} org_graph_events=#{result[:org_graph_events]} " \
      "forgotten_skipped=#{result[:forgotten_skipped]} " \
      "person_development=#{result[:person_development].to_h.sort.to_h} " \
      "levels_skipped_while_rebuilding=#{result[:levels_skipped_while_rebuilding]} " \
      "people_skipped_while_rebuilding=#{result[:people_skipped_while_rebuilding]} " \
      "leavings_held_while_rebuilding=#{result[:leavings_held_while_rebuilding]} " \
      "errors=#{result[:errors].size}"
    )
    OrgGraph::PersonDevelopmentSweepJob.perform_later(tenant, correlation_id: job_id) if tenant.reload.person_development_fed?
    log_skipped_assignments(tenant)
    ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.check_no_admin }
  end

  private

  # The titles no one holding them can be placed by, so a renamed HRIS title
  # doesn't leave its holders on their old assignment unnoticed
  # (https://github.com/espaliahq/espalia/issues/436). It reads the current
  # people through the resolution the integrations page lists, so it names
  # the same gaps the page does.
  def log_skipped_assignments(tenant)
    sets = ActsAsTenant.with_tenant(tenant) { Integrations::HrisTitleResolution.new(tenant).skipped_assignments }
    skipped = SKIP_KEYS.filter_map do |key|
      values = sets[key]
      "#{key}=#{values.size}" if values.any?
    end
    return if skipped.empty?

    Rails.logger.warn("[HrisSyncJob] Titles that cannot be assigned for tenant #{tenant.id}, counted: #{skipped.join(' ')}")
  rescue ProjectionVersion::Rebuilding
    Rails.logger.warn("[HrisSyncJob] Skipped listing unassignable titles for tenant #{tenant.id}: " \
                      "the Org Graph's history is being rebuilt")
  rescue => e
    Rails.logger.warn("[HrisSyncJob] Could not list unassignable titles for tenant #{tenant.id}: #{e.class}")
  end
end
