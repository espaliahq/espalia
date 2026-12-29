# frozen_string_literal: true

# A cell (capability × level) and valence the model proposes for a piece of
# feedback, until a person decides. The
# `person_development/evidence_suggestions` projection writes it from the
# development stream ([#539](https://github.com/espaliahq/espalia/issues/539)
# c3). An accepted suggestion is an EvidenceLinkAdded or EvidenceLinkRevalenced
# carrying `via_suggestion_id`.
#
# One row per evidence × cell, keyed by the suggestion's id. Regenerating
# supersedes the pending set and reuses a superseded suggestion when the model
# proposes the same cell again; a cell someone decided on is never proposed
# again.
#
# Forgetting the person the feedback is about closes their pending rows, and
# so does a publish that retires the suggested capability; nobody decides a
# closed row ([#590](https://github.com/espaliahq/espalia/issues/590)).
class EvidencePlacementSuggestion < ApplicationRecord
  STATUSES = %w[pending accepted edited dismissed superseded closed].freeze
  DECIDED_STATUSES = %w[accepted edited dismissed].freeze
  # A rationale quotes the feedback in one sentence; anything longer is the
  # model rambling, and the hub row has room for one line. A decision model
  # (Jev) writes none, so it may be blank.
  RATIONALE_MAX_LENGTH = 400

  acts_as_tenant :tenant

  belongs_to :tenant
  belongs_to :evidence_item, foreign_key: :evidence_id, inverse_of: false, optional: true
  belongs_to :decided_by, class_name: "Person", inverse_of: false, optional: true

  validates :evidence_id, :person_id, :framework_id, :capability_stable_id, presence: true
  validates :level_ordinal, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :valence, inclusion: { in: EvidenceLink::VALENCES }
  validates :confidence, numericality: { greater_than_or_equal_to: 0, less_than_or_equal_to: 1 }
  validates :rationale, length: { maximum: RATIONALE_MAX_LENGTH }
  validates :status, inclusion: { in: STATUSES }
  validates :provider, inclusion: { in: AiModelConfig::PROVIDERS }
  validates :model, :prompt_version, :generated_at, presence: true

  scope :pending, -> { where(status: "pending") }
  scope :for_evidence, ->(evidence_id) { where(evidence_id: evidence_id) }
  scope :most_confident_first, -> { order(confidence: :desc, generated_at: :asc) }

  # @return [Boolean]
  def pending? = status == "pending"

  # @return [Array(String, Integer)] the cell as the evidence diff keys it
  def cell = [ capability_stable_id, level_ordinal ]

  # @param evidence_ids [Array<String>]
  # @return [Hash{String => Array<EvidencePlacementSuggestion>}] pending rows
  #   per item, most confident first
  def self.pending_by_evidence(evidence_ids)
    return {} if evidence_ids.empty?

    pending.where(evidence_id: evidence_ids).most_confident_first.group_by(&:evidence_id)
  end

  # The hub's count reads the same rows its list shows.
  #
  # @param evidence_ids [Array<String>]
  # @return [Hash{String => Integer}] pending rows per item, only for items with some
  def self.pending_counts(evidence_ids) = pending_by_evidence(evidence_ids).transform_values(&:size)
end
