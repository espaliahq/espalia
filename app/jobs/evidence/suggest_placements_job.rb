# frozen_string_literal: true

# Asks the model where a piece of feedback belongs and records what it says
# on the person's development stream, as suggestions for a person to decide on.
#
# Enqueued by {PersonDevelopment::AsyncHandlers::PlacementSuggester} when
# feedback is recorded or edited, and by the hub's "Suggest again". A no-op
# unless the tenant switched suggestions on and has a model and key configured.
# Each run supersedes the pending set it replaces. Nothing
# here can fail the write that triggered it: it runs after that write
# committed, and every failure ends in "no suggestions". A rebuild of the
# person's assessment is waited out for an hour, then ends the same way.
class Evidence::SuggestPlacementsJob < ApplicationJob
  queue_as :default

  # Every run is a paid model call, so a run is asked for at most once per
  # item in this window, however it is asked for.
  REQUEST_INTERVAL = 1.minute

  # How long a model's answer about an item, empty or not, keeps the
  # self feedback backfill from asking again.
  ANSWER_REMEMBERED = 90.days

  GIVE_UP = ->(job, error) { Rails.logger.warn("[evidence-suggestions] #{job.arguments.first}: gave up, #{ErrorReportLog.describe(error)}") }

  retry_on Evidence::SuggestionModel::RateLimited, wait: :polynomially_longer, attempts: 5, &GIVE_UP
  retry_on Evidence::SuggestionModel::Unavailable, wait: :polynomially_longer, attempts: 3, &GIVE_UP

  # An hour of tries, as {OrgGraph::RecordSignedInPersonJob} has it.
  REBUILD_ATTEMPTS = 60

  # Checked before the paid call too, so a rebuild costs a repeat only when
  # it starts while the model is answering.
  retry_on ProjectionVersion::Rebuilding, wait: 1.minute, attempts: REBUILD_ATTEMPTS, &GIVE_UP

  discard_on Evidence::SuggestionModel::Rejected do |job, error|
    Rails.logger.warn("[evidence-suggestions] #{job.arguments.first}: request rejected, #{ErrorReportLog.describe(error)}")
  end

  # Enqueues a run unless one was asked for inside the window (a double
  # "Suggest again", a backfill run twice). A run scheduled for later holds
  # its claim until it is due; an enqueue that fails, or raises, gives the
  # claim back.
  #
  # @param evidence_id [String]
  # @param wait [ActiveSupport::Duration] how long until the run is due
  # @return [Symbol] :enqueued, :already_requested, or :failed
  def self.request_run(evidence_id, wait: 0.seconds)
    key = "evidence-suggestions:requested:#{evidence_id}"
    return :already_requested unless Rails.cache.write(key, true, expires_in: wait + REQUEST_INTERVAL, unless_exist: true)

    begin
      job = set(wait: wait).perform_later(evidence_id)
    rescue StandardError
      Rails.cache.delete(key)
      raise
    end
    return :enqueued if job && job.successfully_enqueued?

    Rails.cache.delete(key)
    :failed
  end

  # @param evidence_id [String]
  # @return [String] the cache key set once the model answered about the item
  def self.answered_key(evidence_id) = "evidence-suggestions:answered:#{evidence_id}"

  # @param evidence_id [String]
  def perform(evidence_id)
    item = ActsAsTenant.without_tenant { EvidenceItem.find_by(id: evidence_id) }
    return if item.nil?

    ActsAsTenant.with_tenant(item.tenant) { generate(item) }
  end

  # Where whoever is asked to place the item hears that suggestions exist.
  # Deliberately empty here; the placement notifier will hook in here.
  #
  # @param item [EvidenceItem]
  def after_generate(item); end

  private

  def generate(item)
    return unless suggestable?(item)

    prompt = Evidence::PlacementPrompt.new(item)
    return unless prompt.available?

    refuse_while_rebuilding!(item)
    asked_about = item.content
    model = Evidence::SuggestionModel.new(tenant: item.tenant)
    proposals = model.suggest(prompt).select { |p| usable?(prompt, p) }.uniq { |p| [ p.capability_stable_id, p.level_ordinal ] }
    return unless store(item, proposals, model: model, asked_about: asked_about)

    Rails.cache.write(self.class.answered_key(item.id), Time.current, expires_in: ANSWER_REMEMBERED)
    after_generate(item)
  end

  STORES = [ PersonDevelopment::Events::EvidencePlacementSuggestionsSuperseded, PersonDevelopment::Events::EvidencePlacementSuggested ].freeze
  private_constant :STORES

  def refuse_while_rebuilding!(item)
    stream = EventStreamNaming.person_development_stream(item.person_id, item.framework_id, tenant: item.tenant)
    ProjectionVersion.writing_stream(stream, what: "This assessment") do
      ProjectionVersion.unless_rebuilding(*Projections::RebuildReaders.of(STORES), message: "This assessment is being rebuilt.") { }
    end
  end

  # Feedback an HRIS sync or a system job wrote carries no one's judgement to
  # place, however the run was asked for.
  def suggestable?(item)
    item.tenant.evidence_suggestions_enabled? && Evidence::SuggestionModel.configured?(item.tenant) &&
      item.link_status == "active" && !Person.forgotten.exists?(id: item.person_id) &&
      !PersonDevelopment::AsyncHandlers::PlacementSuggester::NON_HUMAN_SURFACES.include?(item.recorded_via.to_s)
  end

  # The schema keeps each field to known values; only the framework can say
  # which pairs exist, and what is already linked or was turned down.
  def usable?(prompt, proposal)
    prompt.open_cell?(proposal.capability_stable_id, proposal.level_ordinal) &&
      EvidenceLink::VALENCES.include?(proposal.valence)
  end

  # Runs for one item are serialised (an edit and its original, or a double
  # "Suggest again", can overlap), and a run whose feedback was edited or
  # withdrawn while the model was answering stores nothing: the edit's own
  # run is coming. A run whose person was forgotten meanwhile stores nothing
  # too.
  #
  # @return [Boolean] whether a set was stored
  def store(item, proposals, model:, asked_about:)
    AuditMetadata.with(acting_via: :system, correlation_id: job_id) do
      AuditMetadata.wrap_event_store do
        PersonDevelopment::SuggestionWrites.with_aggregate(item.person_id, item.framework_id, evidence_ids: [ item.id ]) do |aggregate|
          next false if EvidenceItem.where(id: item.id).pick(:content) != asked_about
          aggregate.suggest_placements(item.id, proposals: proposals.map { proposal_data(it) }, provider: model.provider,
                                       model: model.model, prompt_version: model.prompt_version,
                                       generated_at: Time.current.iso8601(6))
          true
        end
      end
    end
  rescue PersonDevelopment::Aggregate::CommandError
    false
  end

  def proposal_data(proposal)
    {
      capability_stable_id: proposal.capability_stable_id, level_ordinal: proposal.level_ordinal,
      valence: proposal.valence, confidence: proposal.confidence.round(2).to_s,
      rationale: proposal.rationale&.truncate(EvidencePlacementSuggestion::RATIONALE_MAX_LENGTH)
    }
  end
end
