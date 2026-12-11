# frozen_string_literal: true

# Reconciles every HRIS-held person in a fed tenant, and the manager of
# every assigned person Espalia holds, so a title mapping edited since, a
# reconcile the domain refused, or a manager change whose date has come,
# catches up without waiting for that person's next Org Graph change. It
# then withdraws every inactive person Espalia holds who still takes part,
# as no Org Graph change ever reaches them. It runs after each HRIS sync and
# once a day ({OrgGraph::PersonDevelopmentDailySweepJob}).
#
# Each person is one short transaction under their stream lock and the
# cut-over hold, so the run never holds the sync's lock and a cut-over
# waits for one person, not the whole sweep. Running it twice changes nothing the
# second time. A projection rebuild refuses the sweep, or a person's
# reconcile, and those it skips are counted under `skipped_while_rebuilding`;
# the next sync's sweep takes them up. Refused whole, it cannot tell who takes
# part, so it counts everyone it might have taken: every person the HRIS
# holds, every active person Espalia holds, and every inactive person
# Espalia holds. The log holds counts and person ids only.
#
# @example
#   OrgGraph::PersonDevelopmentSweepJob.perform_later(tenant)
class OrgGraph::PersonDevelopmentSweepJob < ApplicationJob
  queue_as :default
  limits_concurrency to: 1, key: ->(tenant, **) { "org_graph_person_development_sweep:#{tenant.id}" }, duration: 1.hour

  # @param tenant [Tenant]
  # @param correlation_id [String, nil] the sync run it follows
  # @param acting_via [Symbol] :hris after a sync, :system for the daily run
  # @return [Hash{Symbol => Integer}] a count for each change kind made,
  #   `skipped_while_rebuilding` and `errors`
  def perform(tenant, correlation_id: nil, acting_via: :hris)
    counts = Hash.new(0)
    ActsAsTenant.with_tenant(tenant) do
      AuditMetadata.with(acting_via:, correlation_id: correlation_id || job_id) do
        AuditMetadata.wrap_event_store do
          sweepable(counts).each { |person_id| sweep(tenant, person_id, counts, :reconcile) }
          espalia_held_leavers(counts).each { |person_id| sweep(tenant, person_id, counts, :offboard_espalia_held) }
        end
      end
    end
    Rails.logger.info("[OrgGraph::PersonDevelopmentSweep] tenant=#{tenant.id} " +
                      counts.sort.map { |kind, count| "#{kind}=#{count}" }.join(" "))
    counts.to_h
  end

  private

  # A leaver with no assignment has nothing left to reconcile until they
  # return. Someone Espalia holds is reconciled for their manager only, so
  # only while they are assigned. A rebuild empties the assignments first,
  # so it skips everyone.
  def sweepable(counts)
    ProjectionVersion.unless_rebuilding(*OrgGraph::PersonDevelopmentFeed::PLANNED_FROM) do
      assigned = PersonFrameworkAssignment.select(:person_id)
      Person.hris_managed.where(status: "active")
        .or(Person.hris_managed.where(id: assigned))
        .or(Person.where(hris_source: nil, status: "active", id: assigned))
        .ids
    end
  rescue ProjectionVersion::Rebuilding
    counts[:skipped_while_rebuilding] = Person.hris_managed.count + Person.where(hris_source: nil, status: "active").count
    []
  end

  def espalia_held_leavers(counts)
    ProjectionVersion.unless_rebuilding(*OrgGraph::PersonDevelopmentFeed::PLANNED_FROM) do
      open_enrollments = AssessmentCycleEnrollment.active.joins(:cycle).where(assessment_cycles: { status: "open" })
      Person.inactive.where(hris_source: nil)
        .where(id: open_enrollments.select(:person_id)).or(Person.inactive.where(hris_source: nil, id: PersonFrameworkAssignment.select(:person_id)))
        .ids
    end
  rescue ProjectionVersion::Rebuilding
    counts[:skipped_while_rebuilding] += Person.inactive.where(hris_source: nil).count
    []
  end

  # A feed per person, so a rebuild that ends mid-run leaves no one planned
  # from the framework, roles and levels read before it.
  def sweep(tenant, person_id, counts, step)
    OrgGraph::PeopleCutover.hold_off(tenant) do
      next unless tenant.person_development_fed?

      changes = ActiveRecord::Base.transaction do
        OrgGraph::Repository.new.lock_person(person_id)
        OrgGraph::PersonDevelopmentFeed.new(tenant).public_send(step, person_id)
      end
      changes.each { counts[it] += 1 }
    end
  rescue ProjectionVersion::Rebuilding
    counts[:skipped_while_rebuilding] += 1
  rescue => e
    Rails.logger.warn("[OrgGraph::PersonDevelopmentSweep] tenant=#{tenant.id} person=#{person_id} refused: #{e.class}: #{e.message}")
    counts[:errors] += 1
  end
end
