# frozen_string_literal: true

# Publishes a framework draft in the background.
#
# Publishing rebuilds the published projection and then, in the same
# transaction, migrates every assigned person's ratings, evidence and comments
# onto the new version (`FrameworkVersionMigrationSync`) — one PersonDev stream
# replay per person. For a real framework that is far too slow for a web
# request, so {Operations::Frameworks::PublishVersion} records a
# {FrameworkPublication} and enqueues this job; the record is what the UI
# reads to show "Publishing…" and to refuse a second request while this runs.
#
# Authorization is re-checked here as the requester (their TenantUser rebuilds
# the same {AuthorizationContext} the web uses), so a publish right revoked
# between request and run is refused rather than honoured. A requester the
# tenant no longer admits ({TenantUser.admitted}) has no right left: one who
# has left, or one whose membership is refused for its tie, publishes nothing.
#
# The record's lifecycle is the invariant: every exit — success, a domain
# refusal, an authorization refusal, or an unexpected error — stamps
# `finished_at`, so the in-flight lock can never outlive the work. Unexpected
# errors are recorded, reported and then re-raised so the queue shows them.
# A refusal while the framework or an assessment rebuilds is the exception:
# the request stays running, its start restamped so it is never reaped as
# abandoned, and this job tries again in a minute, for an hour at most.
# After that, or when the retry cannot be queued, the request fails like any
# other, with nothing published, and the requester can publish again.
# The requester always learns the outcome by notification; the header's draft
# pill and Publish button are cleared by the projection that handles the
# `FrameworkVersionPublished` event, whoever published.
class Frameworks::PublishVersionJob < ApplicationJob
  queue_as :default
  # An hour of tries, as {OrgGraph::RecordSignedInPersonJob} has it.
  RETRY_ATTEMPTS = 60

  # @param publication [FrameworkPublication] the queued request
  # @return [void]
  def perform(publication)
    return unless claim(publication)

    ActsAsTenant.with_tenant(publication.tenant) do
      requester = framework = nil
      unexpected = nil

      begin
        requester = publication.requested_by
        framework = FrameworkState::Framework.find_by!(framework_id: publication.framework_id)
        publish(framework, requester)
        publication.update!(status: :succeeded, published_version: framework.reload.current_published_version)
      rescue ProjectionVersion::Rebuilding
        return if executions < RETRY_ATTEMPTS && try_again_later(publication)

        publication.update!(status: :failed, error_message: rebuild_refusal(publication))
      rescue Pundit::NotAuthorizedError
        publication.update!(status: :failed, error_message: "You no longer have permission to publish this framework.")
      rescue RuntimeError => e
        publication.update!(status: :failed, error_message: e.message)
      rescue StandardError => e
        unexpected = e
        Rails.logger.error("[PublishVersionJob] #{publication.id} #{ErrorReportLog.describe(e)}")
        publication.update!(status: :failed, error_message: "Something went wrong while publishing; the error has been logged.")
      ensure
        publication.update_columns(finished_at: Time.current, updated_at: Time.current) unless retrying
      end

      notify(publication, framework, requester || publication.requested_by)
      raise unexpected if unexpected
    end
  end

  private

  # Compare-and-set: only the first worker to see the row queued runs it, so a
  # redelivered job cannot publish twice. A retry keeps its job id, so it
  # reclaims the row it left running; a first run, redelivered or not, can't.
  def claim(publication)
    claimable = FrameworkPublication.queued
    claimable = claimable.or(FrameworkPublication.running.where(job_id:)) if executions > 1
    claimed = claimable.where(id: publication.id)
      .update_all(status: FrameworkPublication.statuses[:running], started_at: Time.current, job_id: job_id)
    publication.reload if claimed == 1
    claimed == 1
  end

  # @return [Boolean] whether the retry was queued
  def try_again_later(publication)
    publication.update!(started_at: Time.current)
    queued = retry_job(wait: 1.minute)
    raise enqueue_error if enqueue_error
    @retrying = queued != false
  rescue *ENQUEUE_ERRORS => e
    Rails.error.report(e, handled: true, context: { publication_id: publication.id })
    @retrying = false
  end

  def rebuild_refusal(publication)
    return "A rebuild held this publish and its retry could not be queued, so nothing was published. Publish again." if @retrying == false

    "A rebuild kept this publish waiting for an hour, so nothing was published. Publish again."
  end

  def retrying = @retrying == true

  def publish(framework, requester)
    raise Pundit::NotAuthorizedError, "the requester is no longer admitted" unless TenantUser.admitted.exists?(id: requester.id)

    context = AuthorizationContext.new(user: requester.user, tenant_user: requester, person: requester.person)
    Pundit.authorize(context, framework, :publish?)

    AuditMetadata.with(acting_via: :system, actor_id: requester.person_id&.to_s, correlation_id: job_id) do
      AuditMetadata.wrap_event_store do
        Frameworks::CommandHandler.new.publish_version(framework.framework_id, requester.person_id&.to_s)
      end
    end
  end

  # A notification failure must not mask the outcome already recorded. A
  # requester who has left hears nothing, as {Person#ensure_user!} has it. The
  # membership and its person are read afresh, as either may have changed
  # while the publish ran.
  def notify(publication, framework, requester)
    person = requester.reload.person
    return unless person.nil? || person.admitted?

    FrameworkPublishedNotifier.with(
      tenant_id: publication.tenant_id,
      framework_id: publication.framework_id,
      framework_name: framework&.name || "Framework",
      version: publication.draft_version,
      succeeded: publication.succeeded?,
      error: publication.error_message
    ).deliver(requester.user)
  rescue StandardError => e
    Rails.error.report(e, handled: true, severity: :error, context: { publication_id: publication.id, job: self.class.name })
  end
end
