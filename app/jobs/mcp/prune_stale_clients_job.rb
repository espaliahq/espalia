# frozen_string_literal: true

# Removes DCR-registered OAuth clients that haven't seen activity in
# `Mcp::Application::STALE_AFTER` (30 days by default). Every fresh `claude`
# install creates a new application via Dynamic Client Registration, so
# without this the oauth_applications table grows unbounded.
#
# Scope: only applications created via DCR (dynamically_registered_at is
# set). Manually-created admin apps are never touched. For each stale
# app, the rows that reference it are deleted first so the
# oauth_applications FK doesn't block the parent delete; this is
# explicit rather than ON DELETE CASCADE so the same FK keeps protecting
# admin-created rows against accidental destruction.
#
# Clients are deleted a batch at a time, each batch in its own transaction,
# so a batch that fails rolls back alone and the rest of the run goes on.
# A run with a failed batch then fails the job; the next night's run retries.
class Mcp::PruneStaleClientsJob < ApplicationJob
  # Raised after a run in which any batch failed. Names only the count.
  class BatchesFailed < StandardError
    # @param count [Integer] batches that failed
    def initialize(count)
      super("#{count} prune batch(es) failed")
    end
  end

  queue_as :default

  BATCH_SIZE = 500

  # Every foreign key to oauth_applications, by model and column. A test
  # compares this with the schema, so a new reference can't block the job.
  DEPENDENTS = {
    Mcp::AccessToken => :application_id,
    Mcp::AccessGrant => :application_id,
    Mcp::PendingApproval => :client_application_id
  }.freeze

  # @param cutoff [ActiveSupport::Duration, Time, nil] override window;
  #   nil uses Mcp::Application::STALE_AFTER. Tests pass a Duration; ops
  #   can pass an absolute Time via a one-off enqueue.
  # @param batch_size [Integer] clients deleted per transaction
  # @return [Hash{Symbol => Integer}] clients deleted, and batches that failed
  # @raise [BatchesFailed] after the run, when any batch failed
  def perform(cutoff: nil, batch_size: BATCH_SIZE)
    threshold = resolve_threshold(cutoff)
    deleted = failed = 0

    candidate_ids(threshold).each_slice(batch_size) do |ids|
      deleted += prune_batch(ids, threshold)
    rescue ActiveRecord::ActiveRecordError => e
      failed += 1
      Rails.error.report(e, handled: true, context: { job: self.class.name, batch_size: ids.size })
    end

    Rails.logger.info("[mcp_prune] deleted #{deleted} DCR clients older than #{threshold.iso8601}, failed_batches=#{failed}")
    raise BatchesFailed, failed if failed.positive?

    { deleted:, failed: }
  end

  private

  def candidate_ids(threshold)
    Mcp::Application.dcr_stale(cutoff: threshold).order(:id).pluck(:id)
  end

  # Locking the clients first makes a token or approval being written for one
  # of them finish before the re-check, which then reads it; one written after
  # the lock waits for this transaction. Only clients still stale are deleted.
  def prune_batch(ids, threshold)
    Mcp::Application.transaction do
      locked_ids = Mcp::Application.where(id: ids).order(:id).lock.pluck(:id)
      stale_ids = Mcp::Application.dcr_stale(cutoff: threshold).where(id: locked_ids).pluck(:id)

      ActsAsTenant.without_tenant do
        DEPENDENTS.each { |model, column| model.where(column => stale_ids).delete_all }
      end
      Mcp::Application.where(id: stale_ids).delete_all
    end
  end

  def resolve_threshold(cutoff)
    case cutoff
    when nil                       then Mcp::Application::STALE_AFTER.ago
    when ActiveSupport::Duration   then cutoff.ago
    when Time, ActiveSupport::TimeWithZone then cutoff
    else raise ArgumentError, "unsupported cutoff #{cutoff.class}"
    end
  end
end
