# frozen_string_literal: true

# Refuses a write on a closed evidence request with one wording that names no
# one. Forgetting the person a request is about closes it; the subject check
# covers a request the reconcile has not reached yet.
module Operations::Assessments::OpenRequestOnly
  private

  # @param request [EvidenceRequest]
  # @raise [Operations::Base::ParameterError] when the request is closed
  def refuse_closed_request!(request)
    return unless request.closed? || request.assessee&.forgotten?

    raise Operations::Base::ParameterError, EvidenceRequest::CLOSED_REFUSAL
  end
end
