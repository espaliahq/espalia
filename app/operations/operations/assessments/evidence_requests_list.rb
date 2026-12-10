# frozen_string_literal: true

# Lists evidence requests addressed to the caller (incoming) and ones the
# caller made (outgoing). Read — :none. Both lists hold only requests the
# caller is a party to, so they need no per-record check. A request about a
# forgotten person is left out, as their record is closed to everyone, and so
# is a closed one: no one can act on it.
#
# With `about`, both lists narrow to requests about that person, and
# `asked_by_them` adds the requests they made about themselves that the
# caller reads as someone in their manager line. Each one passes
# EvidenceRequestPolicy#show?; the caller can read them but not act on them.
class Operations::Assessments::EvidenceRequestsList < Operations::Base
  description "List feedback / evidence requests addressed to you (incoming) and ones you've made (outgoing), " \
              "each with when it was requested, due, last reminded, and responded to, declined (with the " \
              "reason) or cancelled. Pass `about` (a person id) to keep only requests about that person; if " \
              "you are in their manager line, `asked_by_them` also lists the requests they made about " \
              "themselves, which you can read but not act on."
  category :read
  approval :none

  parameter :status, String, allowed: EvidenceRequest::LISTED_STATUSES
  parameter :about, String

  UUID_FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  def policy_check
    raise Pundit::NotAuthorizedError, "not linked to a person" if context.person.nil?

    authorize EvidenceRequest, :index?, policy_class: EvidenceRequestPolicy
  end

  # @return [Hash] { incoming: [...], outgoing: [...] }, plus asked_by_them: [...] with `about`
  def perform
    person_id = context.person.id
    lists = {
      incoming: serialize(EvidenceRequest.incoming_for(person_id)),
      outgoing: serialize(EvidenceRequest.outgoing_for(person_id))
    }
    return lists if about.nil?

    lists.merge(asked_by_them: serialize(asked_by_them))
  end

  private

  def about
    return @about if defined?(@about)

    id = params[:about].presence
    if id && !(UUID_FORMAT.match?(id) && Person.exists?(id: id))
      raise Operations::Base::ParameterError, "about must be the id of a person in this workspace"
    end
    @about = id
  end

  # The same answer EvidenceRequestPolicy#show? gives each of these requests:
  # the caller is no party, the person asked about themselves, and the caller
  # is above them in the line.
  def asked_by_them
    caller = context.person
    return EvidenceRequest.none unless caller.line_below.exists?(id: about)

    EvidenceRequest.where(person_id: about, requested_by_id: about)
      .where.not(requested_by_id: caller.id).where.not(requestee_person_id: caller.id)
  end

  def serialize(scope)
    scope = scope.about_remembered.where.not(status: "closed")
    scope = scope.where(person_id: about) if about
    scope = scope.where(status: params[:status]) if params[:status].present?
    scope.recent_first.includes(:requester, :requestee).map do |req|
      {
        request_id: req.id,
        status: req.status,
        framework_id: req.framework_id,
        capability_stable_id: req.capability_stable_id,
        level_ordinal: req.level_ordinal,
        requester: { id: req.requested_by_id, name: req.requester&.name },
        requestee: { id: req.requestee_person_id, name: req.requestee&.name },
        message: req.message,
        requested_at: req.requested_at&.iso8601,
        due_at: req.due_at&.iso8601,
        last_reminded_at: req.last_reminded_at&.iso8601,
        responded_at: req.responded_at&.iso8601,
        declined_at: req.declined_at&.iso8601,
        decline_reason: req.decline_reason,
        cancelled_at: req.cancelled_at&.iso8601,
        reminders: req.reminder_history,
        evidence_id: req.evidence_id
      }
    end
  end
end
