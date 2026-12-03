# frozen_string_literal: true

# Authorization policy for {PersonDevelopmentComment}.
#
# Permission model:
# - Index/show on the assessment: assessee + everyone in their manager
#   hierarchy + an active rating delegate + the recorded reporting manager
#   while employed + tenant admin.
# - Post (create): the same, less the recorded reporting manager outside
#   the hierarchy, who reads only. Commenting on someone else's development without
#   visibility into the assessment is not a valid scenario in the
#   domain; conversation context follows the assessment's audience.
# - Update: original author only. Admins do NOT override — editing
#   re-writes the author's words, which is a domain judgement admins
#   lack (mirrors {EvidencePolicy#update?}).
# - Destroy: original author + tenant admin (cleanup affordance for
#   abuse/cleanup, mirrors {EvidencePolicy#withdraw?}).
#
# Comments are NOT frozen during alignment — these checks are
# independent of `participant.status`.
#
# The record is a {PersonFrameworkAssignment} for index/create actions
# (we authorize at the assessment level — no comment yet) and a
# {PersonDevelopmentComment} for actions on an existing comment.
#
class PersonDevelopmentCommentPolicy < ApplicationPolicy
  include ForgottenSubjectRefusal
  include RecordedRaterRead

  # @return [Boolean]
  def index? = read_comments?

  # @return [Boolean]
  def show? = read_comments?

  # @return [Boolean]
  def create? = view_assessment?

  # @return [Boolean]
  def update?
    return false unless person.present?
    return false unless record.is_a?(PersonDevelopmentComment)
    return false if record.deleted?

    record.author_id == person.id
  end

  # @return [Boolean]
  def destroy?
    return false unless person.present?
    return false unless record.is_a?(PersonDevelopmentComment)
    # Reject redundant deletes on already-deleted comments. The aggregate
    # would raise CommandError anyway, but rejecting at the policy keeps
    # the controller's flash messaging consistent with `update?`, which
    # mirrors the same guard.
    return false if record.deleted?
    return true if tenant_admin?

    record.author_id == person.id
  end

  private

  def read_comments?
    view_assessment? || (person.present? && !subject_forgotten? && recorded_rater?)
  end

  # The record may be a {PersonFrameworkAssignment} (collection-level) or
  # a {PersonDevelopmentComment} (member-level). Both expose `person_id` and
  # `framework_id`.
  def view_assessment?
    return false unless person.present?
    return false if subject_forgotten?
    return true if tenant_admin?
    return true if record.person_id == person.id
    return true if active_rating_delegate?

    assessee = Person.find_by(id: record.person_id)
    assessee&.managed_by?(person) || false
  end

  # An active manager-rating delegate participates in the assessment like a
  # manager, so they see and post comments. Mirrors
  # {AssessmentPolicy#active_rating_delegate?}.
  def active_rating_delegate?
    ManagerAssessmentDelegation.active_delegate?(
      person_id: record.person_id,
      framework_id: record.framework_id,
      delegate_person_id: person.id
    )
  end
end
