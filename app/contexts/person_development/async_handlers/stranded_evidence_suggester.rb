# frozen_string_literal: true

# Async RES handler that asks for a new placement for each piece of feedback a
# publish stranded: an item whose last link sat on a capability the publish
# archived, so it now waits on Feedback to place (#616). It runs after the
# publish committed, through {Evidence::SuggestPlacementsJob}, so the publish
# never waits on the model.
#
# Safe to run twice: an item already placed again, already holding a
# suggestion since the publish, or one the model has answered about since,
# is left alone, and a run asked for inside the job's window is claimed once.
# Runs are spread {PER_MINUTE} to a minute across every person the publish
# migrated, by a counter per published version.
#
# NOT a projection, for the reason {PlacementSuggester} gives.
class PersonDevelopment::AsyncHandlers::StrandedEvidenceSuggester < ApplicationJob
  prepend RailsEventStore::AsyncHandler

  PER_MINUTE = Evidence::SelfFeedbackBackfill::DEFAULT_PER_MINUTE

  # Long enough for the slowest spread a publish could schedule to finish.
  SLOT_COUNTER_KEPT = 1.day

  # @return [Array<Class>] events this handler subscribes to
  def self.handled_events
    [ PersonDevelopment::Events::FrameworkVersionMigrated ]
  end

  # Items a publish stranded that may still get a suggestion: human-written,
  # about someone remembered, with no pending or decided suggestion since the
  # publish. One from before was about the retired cell, so it does not count.
  #
  # @param scope [ActiveRecord::Relation<EvidenceItem>]
  # @return [ActiveRecord::Relation<EvidenceItem>] oldest first
  def self.candidates(scope)
    since = EvidencePlacementSuggestion.where(status: Evidence::SelfFeedbackBackfill::SETTLED_STATUSES)
      .where("evidence_placement_suggestions.evidence_id = evidence_items.id")
      .where("evidence_placement_suggestions.generated_at >= (#{stranded_at_sql})")
    scope.stranded
      .where.not(since.arel.exists)
      .where.not(person_id: Person.forgotten.select(:id))
      .where(human_written)
      .order(:recorded_at, :id)
  end

  # {candidates} the model has not answered about since the publish.
  #
  # @param scope [ActiveRecord::Relation<EvidenceItem>]
  # @return [Array<String>] item ids, oldest first
  def self.waiting(scope)
    rows = candidates(scope).pluck(:id, Arel.sql("(#{stranded_at_sql})"))
    return [] if rows.empty?

    answered = Rails.cache.read_multi(*rows.map { Evidence::SuggestPlacementsJob.answered_key(it.first) })
    rows.reject { |id, stranded_at|
      at = answered[Evidence::SuggestPlacementsJob.answered_key(id)]
      at.is_a?(Time) && at >= stranded_at
    }.map(&:first)
  end

  # When a publish last stranded the item in the outer query.
  def self.stranded_at_sql
    EvidenceLink.archived_by_publish.where("evidence_links.evidence_id = evidence_items.id")
      .select("MAX(evidence_links.removed_at)").to_sql
  end
  private_class_method :stranded_at_sql

  # Like the job, never items an HRIS sync or a system job wrote.
  def self.human_written
    via = EvidenceItem.arel_table[:recorded_via]
    via.eq(nil).or(via.not_in(PersonDevelopment::AsyncHandlers::PlacementSuggester::NON_HUMAN_SURFACES))
  end

  # @param event [RubyEventStore::Event]
  def perform(event)
    tenant = Tenant.find_by(id: event.metadata[:tenant_id])
    return unless tenant && Evidence::PlacementSuggestionRows.regenerable?(tenant)

    archived = Array(event.data[:mappings]).map(&:with_indifferent_access)
      .select { it[:mapping_type] == "archived" }.map { it[:from_stable_id] }
    return if archived.empty?

    ActsAsTenant.with_tenant(tenant) do
      ids = self.class.waiting(stranded_by(event, archived))
      ids.each { |id| request_run(id, event) }
    end
  end

  private

  # One item the queue refused is reported, and the rest are still asked about;
  # the stranded backfill finds it again.
  def request_run(id, event)
    Evidence::SuggestPlacementsJob.request_run(id, wait: wait_for(event))
  rescue *ENQUEUE_ERRORS => e
    Rails.error.report(e, handled: true, context: { evidence_id: id, job: Evidence::SuggestPlacementsJob.name })
  end

  def stranded_by(event, archived)
    links = EvidenceLink.for_person(event.metadata[:person_id]).for_framework(event.data[:framework_id])
      .where(capability_stable_id: archived, removal_reason: "framework_migration_archived")
    EvidenceItem.where(id: links.select(:evidence_id))
  end

  def wait_for(event)
    key = "evidence-suggestions:stranded-slot:#{event.metadata[:tenant_id]}:#{event.data[:framework_id]}:#{event.data[:new_version]}"
    Rails.cache.write(key, 0, expires_in: SLOT_COUNTER_KEPT, unless_exist: true)
    slot = [ Rails.cache.increment(key).to_i - 1, 0 ].max
    (slot / PER_MINUTE).minutes
  end
end
