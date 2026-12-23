# frozen_string_literal: true

# Enrolls every currently-eligible person into an assessment cycle in the
# background. Bulk enrollment is far too heavy for a request: each person's
# enrollment replays their PersonDevelopment stream AND seeds carried-forward
# ratings from their prior cycle (potentially hundreds of events per person),
# so a real cohort reliably blows the HTTP timeout — the failure that
# motivated this job.
#
# Each person enrolls in their own transaction (mirroring the old inline
# loop): a domain failure on one person — e.g. a race with an admin enrolling
# them by hand — is counted and logged, never fatal to the rest. Re-running
# the job is safe: already-enrolled people are skipped by the aggregate and
# seeding is idempotent per side.
#
# A person whose assessment is rebuilding is left for later: once the rest
# are done the job enqueues itself again for those people alone, if they are
# still eligible then, carrying the tally, and the admin hears the outcome
# once, at the end. After an hour of tries, whoever is still rebuilding is
# reported as skipped.
#
# Events carry `acting_via: "system"` provenance with the enrolling admin as
# `actor_id` (and as the domain-level `enrolled_by` on each event); the job id
# correlates everything one run produced.
class AssessmentCycles::BulkEnrollmentJob < ApplicationJob
  queue_as :default

  RETRY_WAIT = 1.minute
  # An hour of tries, as {OrgGraph::RecordSignedInPersonJob} has it.
  RETRY_ATTEMPTS = 60

  # @param cycle [AssessmentCycle] the open cycle to fill
  # @param enrolled_by [String, nil] person_id of the admin who requested it
  # @param enrolled_before [Integer] people earlier runs of this request enrolled
  # @param skipped_before [Array<String>] ids of people earlier runs skipped
  # @param tries_before [Integer] earlier runs of this request
  # @param deferred [Array<String>, nil] ids of people an earlier run left
  #   while they were rebuilding; a retry tries only them
  # @return [void]
  def perform(cycle, enrolled_by: nil, enrolled_before: 0, skipped_before: [], tries_before: 0, deferred: nil)
    AuditMetadata.with(acting_via: :system, actor_id: enrolled_by, correlation_id: job_id) do
      ActsAsTenant.with_tenant(cycle.tenant) do
        enrolled = enrolled_before
        skipped = Person.where(id: skipped_before).to_a
        rebuilding = []
        command_handler = AssessmentCycles::CommandHandler.new

        people = deferred ? cycle.eligible_people.where(id: deferred) : cycle.eligible_people.where.not(id: skipped_before)
        people.find_each do |person|
          role_id, level_id = assignment_role_level(cycle, person.id)
          ActiveRecord::Base.transaction do
            # wrap_event_store is the bridge that stamps the thread-local
            # AuditMetadata onto RES event metadata — AuditMetadata.with
            # alone only sets the thread-local (see the reminder sweep job).
            AuditMetadata.wrap_event_store do
              command_handler.enroll(
                cycle.cycle_id, person.id, enrolled_by: enrolled_by,
                role_id: role_id, level_id: level_id
              )
            end
          end
          enrolled += 1
        rescue ProjectionVersion::Rebuilding
          rebuilding << person
        rescue RuntimeError, ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => e
          skipped << person
          Rails.error.report(e, handled: true, severity: :warning,
                                context: { cycle_id: cycle.cycle_id, person_id: person.id, job: self.class.name })
        end

        Rails.logger.info(
          "[BulkEnrollment] cycle=#{cycle.cycle_id} enrolled=#{enrolled} skipped=#{skipped.size} rebuilding=#{rebuilding.size}"
        )
        tries = tries_before + 1
        next if rebuilding.any? && tries < RETRY_ATTEMPTS && try_again_later(cycle, enrolled_by, enrolled, skipped, rebuilding, tries)

        if rebuilding.any?
          Rails.logger.warn("[BulkEnrollment] cycle=#{cycle.cycle_id} skipped after #{tries} tries during a rebuild: #{rebuilding.map(&:id).join(",")}")
          skipped.concat(rebuilding)
        end

        notify_outcome(cycle, enrolled_by, enrolled, skipped)
      end
    end
  end

  private

  def try_again_later(cycle, enrolled_by, enrolled, skipped, rebuilding, tries)
    queued = self.class.set(wait: RETRY_WAIT)
      .perform_later(cycle, enrolled_by:, enrolled_before: enrolled, skipped_before: skipped.map(&:id), tries_before: tries,
                            deferred: rebuilding.map(&:id)) { |job| raise job.enqueue_error if job.enqueue_error }
    queued != false
  rescue *ENQUEUE_ERRORS => e
    Rails.error.report(e, handled: true, context: { cycle_id: cycle.cycle_id })
    false
  end

  # The enqueue-time flash only promises the eligible count; the outcome —
  # especially partial outcomes — must reach the admin, not just the logs.
  def notify_outcome(cycle, enrolled_by, enrolled, skipped)
    user = Person.find_by(id: enrolled_by)&.ensure_user!
    return if user.nil?

    BulkEnrollmentCompletedNotifier.with(
      tenant_id: cycle.tenant_id,
      cycle_row_id: cycle.id,
      cycle_name: cycle.name,
      enrolled: enrolled,
      skipped_ids: skipped.map(&:id),
      skipped_names: skipped.map(&:name)
    ).deliver(user)
  end

  # The assessed role/level snapshot for the enrollment event — same lookup
  # the single-enroll controller action performs.
  def assignment_role_level(cycle, person_id)
    assignment = PersonFrameworkAssignment.find_by(
      person_id: person_id, framework_id: cycle.framework_id
    )
    [ assignment&.role_id, assignment&.level_id ]
  end
end
