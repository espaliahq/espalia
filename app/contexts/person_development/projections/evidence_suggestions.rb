# frozen_string_literal: true

# Writes {EvidencePlacementSuggestion} rows from the suggestion events on the
# person's development stream: one row per suggestion, keyed by its
# `suggestion_id`, so a rebuild keeps every id the hub and MCP clients hold.
#
# Accepting writes no suggestion event. A link event that carries
# `via_suggestion_id` decides the row: `accepted`, or `edited` when the link's
# valence differs from the one suggested. A decision is final, as on the
# aggregate.
#
# The Org Graph's `PersonForgotten` closes the person's pending rows, so they
# leave every screen. The aggregate still holds them as pending, and
# {PersonDevelopment::SuggestionWrites} refuses every command on a forgotten
# person, so the two never disagree about a write
# ([#590](https://github.com/espaliahq/espalia/issues/590)).
class PersonDevelopment::Projections::EvidenceSuggestions
  PROJECTION_NAME = "person_development/evidence_suggestions"
  CODE_VERSION = 3

  # @return [Array<Class>] event classes this projection handles
  def self.handled_events
    [
      PersonDevelopment::Events::EvidencePlacementSuggested,
      PersonDevelopment::Events::EvidencePlacementSuggestionsSuperseded,
      PersonDevelopment::Events::EvidencePlacementSuggestionDismissed,
      PersonDevelopment::Events::EvidenceLinkAdded,
      PersonDevelopment::Events::EvidenceLinkRevalenced,
      PersonDevelopment::Events::FrameworkVersionMigrated,
      OrgGraph::Events::PersonForgotten
    ]
  end

  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) do
      EvidencePlacementSuggestion.where(tenant_id: tenant.id).delete_all
    end
  end

  # Closes the pending rows of people forgotten before this projection handled
  # `PersonForgotten`, so the table matches what a rebuild writes without a
  # `CODE_VERSION` bump (the exception in event-sourcing.md's bump rules).
  # Predeploy runs it through `events:reconcile`; a second run closes nothing.
  class ForgottenReconciliation
    # @param tenant [Tenant]
    def initialize(tenant)
      @tenant = tenant
    end

    # @return [TenantStreams::Reconciliation::Report] `changed` counts the rows closed
    def call
      closed = ActsAsTenant.with_tenant(@tenant) do
        EvidencePlacementSuggestion.pending.where(person_id: Person.forgotten.select(:id))
          .update_all(status: "closed", updated_at: Time.current)
      end
      TenantStreams::Reconciliation::Report.new(added: 0, removed: 0, changed: closed)
    end
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) { handle(event) }
    broadcast_assessment_sync(event) if event.is_a?(PersonDevelopment::Events::EvidencePlacementSuggestionDismissed)
  end

  private

  def handle(event)
    case event
    when PersonDevelopment::Events::EvidencePlacementSuggested then handle_suggested(event)
    when PersonDevelopment::Events::EvidencePlacementSuggestionsSuperseded then handle_superseded(event)
    when PersonDevelopment::Events::EvidencePlacementSuggestionDismissed then handle_dismissed(event)
    when PersonDevelopment::Events::EvidenceLinkAdded then handle_link(event, event.data[:linked_by_id])
    when PersonDevelopment::Events::EvidenceLinkRevalenced then handle_link(event, event.data[:changed_by_id])
    when PersonDevelopment::Events::FrameworkVersionMigrated then handle_framework_version_migrated(event)
    when OrgGraph::Events::PersonForgotten then handle_forgotten(event)
    end
  end

  # A new suggestion, or a superseded one the model proposed again. An
  # `already_held` event carries the status the table held when it was
  # recorded, and who decided it.
  def handle_suggested(event)
    data = event.data
    row = EvidencePlacementSuggestion.find_or_initialize_by(id: data[:suggestion_id])
    return if row.persisted? && (EvidencePlacementSuggestion::DECIDED_STATUSES + %w[closed]).include?(row.status)

    row.assign_attributes(
      evidence_id: data[:evidence_id], person_id: event.metadata[:person_id], framework_id: event.metadata[:framework_id],
      capability_stable_id: data[:capability_stable_id], level_ordinal: data[:level_ordinal],
      valence: data[:valence], confidence: data[:confidence], rationale: data[:rationale],
      provider: data[:provider], model: data[:model], prompt_version: data[:prompt_version], generated_at: data[:generated_at],
      status: retired_unless_decided(data[:status] || "pending", event), decided_by_id: data[:decided_by_id], decided_at: data[:decided_at], dismiss_reason: nil
    )
    row.save!
  end

  # A suggestion recorded on a capability an earlier publish retired closes,
  # as the publish closed those it found; the aggregate does the same.
  def retired_unless_decided(status, event)
    return status unless status == "pending"

    retired = Projections::Replayer.event_store.read
      .stream(EventStreamNaming.person_development_stream(event.metadata[:person_id], event.metadata[:framework_id]))
      .of_type([ PersonDevelopment::Events::FrameworkVersionMigrated ]).to(event.event_id).to_a
      .any? { |migration| retires?(migration, event.data[:capability_stable_id]) }
    retired ? "closed" : status
  end

  def retires?(migration, stable_id)
    migration.data[:mappings].any? do
      it[:from_stable_id] == stable_id && PersonDevelopment::Aggregate::RETIRING_MAPPINGS.include?(it[:mapping_type])
    end
  end

  # A person's decision after a row closed comes from a stream recorded before
  # publishes closed them, as a closed suggestion refuses every command; the
  # aggregate lets it stand too.
  def decidable = EvidencePlacementSuggestion.where(status: %w[pending closed])

  def handle_superseded(event)
    EvidencePlacementSuggestion.pending.where(id: Array(event.data[:suggestion_ids]))
      .update_all(status: "superseded", updated_at: Time.current)
  end

  def handle_forgotten(event)
    EvidencePlacementSuggestion.pending.where(person_id: event.data[:person_id])
      .update_all(status: "closed", updated_at: Time.current)
  end

  def handle_dismissed(event)
    decidable.where(id: event.data[:suggestion_id]).update_all(
      status: "dismissed", decided_by_id: event.data[:dismissed_by_id], decided_at: event.data[:dismissed_at],
      dismiss_reason: event.data[:reason].presence, updated_at: Time.current
    )
  end

  def handle_link(event, decided_by_id)
    row = event.data[:via_suggestion_id] && decidable.find_by(id: event.data[:via_suggestion_id])
    return unless row

    row.update!(status: event.data[:valence] == row.valence ? "accepted" : "edited",
                decided_by_id: decided_by_id, decided_at: event.metadata[:timestamp] || Time.current)
  end

  # Moves suggestions on a retiring capability onto its survivor, so a
  # dismissal keeps blocking the cell it was about. Where the item already has
  # a suggestion at the survivor's cell, {PersonDevelopment::SuggestionCollision}
  # picks what stays, as the aggregate does; two dismissals both stay. An open
  # suggestion on an archived or split capability closes, as its cell is gone;
  # a decided one stays as it is.
  def handle_framework_version_migrated(event)
    event.data[:mappings].each do |mapping|
      to_stable_id = mapping[:to_stable_id]
      retiring = EvidencePlacementSuggestion.where(person_id: event.metadata[:person_id], framework_id: event.data[:framework_id],
                                                   capability_stable_id: mapping[:from_stable_id])
      if PersonDevelopment::Aggregate::RETIRING_MAPPINGS.include?(mapping[:mapping_type])
        retiring.pending.update_all(status: "closed", updated_at: Time.current)
        next
      end
      next unless %w[same evolved].include?(mapping[:mapping_type])
      next if to_stable_id.nil? || to_stable_id == mapping[:from_stable_id]

      retiring.find_each { rekey(it, to_stable_id) }
    end
  end

  def rekey(retiring, to_stable_id)
    survivor = EvidencePlacementSuggestion.find_by(evidence_id: retiring.evidence_id, level_ordinal: retiring.level_ordinal,
                                                   capability_stable_id: to_stable_id)
    case PersonDevelopment::SuggestionCollision.resolve(retiring: retiring.status, survivor: survivor&.status)
    when :move then retiring.update!(capability_stable_id: to_stable_id)
    when :keep_survivor then retiring.destroy!
    when :replace_survivor
      survivor.destroy!
      retiring.update!(capability_stable_id: to_stable_id)
    end
  end

  # A dismissal shows in the activity feed, and nothing else nudges the open
  # assessment about it. The link events are {EvidenceCollection}'s to announce.
  def broadcast_assessment_sync(event) = Live::AssessmentChannel.broadcast_sync(event)
end
