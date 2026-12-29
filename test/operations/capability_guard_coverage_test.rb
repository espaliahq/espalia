# frozen_string_literal: true

require "test_helper"

# #615: a tool that writes against a capability must check it is active in the
# published framework. A new tool taking `capability_stable_id`, or a row that
# carries a capability (#634), fails here until it is guarded or exempted with
# a reason.
class Operations::CapabilityGuardCoverageTest < ActiveSupport::TestCase
  EXEMPT = {
    "Operations::Assessments::SetEvidenceLinkValence" => "acts only on a link that already exists, so old links can be tidied",
    "Operations::Assessments::RemoveEvidenceLink" => "acts only on a link that already exists, so old links can be tidied"
  }.freeze

  # Ids of stored rows that carry a capability: an example, an evidence
  # request, a placement suggestion, a piece of evidence.
  STORED_ROW_PARAMS = %i[illustration_id request_id suggestion_id evidence_id].freeze

  # Left out: authors edit drafts and tidy retired capabilities, and ask about
  # a retired capability's example while they do.
  AUTHORING = "Operations::Frameworks::"

  GUARDED_BY_OWN_CHECK = {
    "Operations::Assessments::AcceptEvidenceSuggestion" => "its cell check reads only active capabilities bound to the role"
  }.freeze

  STORED_ROW_EXEMPT = {
    "Operations::Assessments::RespondToEvidenceRequest" =>
      "the product owner ruled on #634 that an answer stays on the request's capability; new placement is #616",
    "Operations::Assessments::CancelEvidenceRequest" => "records nothing new on the capability",
    "Operations::Assessments::DeclineEvidenceRequest" => "records nothing new on the capability",
    "Operations::Assessments::NudgeEvidenceRequest" => "records nothing new on the capability",
    "Operations::Assessments::DismissEvidenceSuggestion" => "records nothing new on the capability",
    "Operations::Assessments::UpdateEvidence" => "acts only on evidence that already exists, so old evidence can be tidied",
    "Operations::Assessments::WithdrawEvidence" => "acts only on evidence that already exists, so old evidence can be tidied"
  }.freeze

  def stored_row_writes
    Operations::Registry.all.select do |operation|
      operation.category != :read && !operation.name.start_with?(AUTHORING) &&
        !operation.parameters.key?(:capability_stable_id) &&
        STORED_ROW_PARAMS.any? { |param| operation.parameters.key?(param) }
    end
  end

  def guarded?(operation)
    operation < Operations::CapabilityGuard || operation < Operations::Assessments::RatingCell
  end

  should "guard every write that takes a capability_stable_id" do
    writes = Operations::Registry.all.select do |operation|
      operation.category != :read && operation.parameters.key?(:capability_stable_id)
    end
    assert_operator writes.size, :>=, 11, "the registry should list the capability writes"

    unguarded = writes.reject { |operation| guarded?(operation) || EXEMPT.key?(operation.name) }.map(&:name)
    assert_empty unguarded, "include Operations::CapabilityGuard, or add an EXEMPT entry with a reason"
  end

  should "exempt only operations that still exist and still need it" do
    EXEMPT.each_key do |name|
      operation = name.constantize
      assert operation.parameters.key?(:capability_stable_id), "#{name} no longer takes capability_stable_id"
      assert_not guarded?(operation), "#{name} is guarded now; drop its exemption"
    end
  end

  should "guard every write that takes its capability from a stored row" do
    writes = stored_row_writes
    assert_includes writes, Operations::CalibrationSessions::FlagIllustration

    unguarded = writes.reject do |operation|
      guarded?(operation) || GUARDED_BY_OWN_CHECK.key?(operation.name) || STORED_ROW_EXEMPT.key?(operation.name)
    end
    assert_empty unguarded.map(&:name),
                 "include Operations::CapabilityGuard, or add a STORED_ROW_EXEMPT entry with a reason"
  end

  should "list only stored-row writes that still exist and still need listing" do
    writes = stored_row_writes.map(&:name)
    GUARDED_BY_OWN_CHECK.merge(STORED_ROW_EXEMPT).each_key do |name|
      assert_includes writes, name, "#{name} no longer takes its capability from a stored row"
      assert_not guarded?(name.constantize), "#{name} is guarded now; drop its entry"
    end
  end
end
