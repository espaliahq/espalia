# frozen_string_literal: true

# Web actions for evidence requests, all dispatching the shared
# Operations::Assessments::* classes (web + MCP parity). Create is driven from
# the assessment matrix (per-cell "Request evidence"); respond / decline /
# cancel are driven from the evidence hub.
class EvidenceRequestsController < ApplicationController
  include EvidenceDiffSubmit
  include EvidenceHubReturn

  before_action :require_person

  # respond / decline / nudge / destroy all surface domain rejections the same
  # way: back to the conversation with the message as a flash alert.
  rescue_from Operations::Base::ParameterError,
              PersonDevelopment::Aggregate::CommandError do |e|
    redirect_to hub_return_path, alert: e.message, status: :see_other
  end

  # GET /assessments/:assignment_id/evidence_request_modal — the request form,
  # rendered into the lazy #evidence-request-modal frame for a cell. Without
  # a cell (a conversation's "Ask Jordan for feedback"), a step for choosing
  # one comes first.
  def modal
    @modal_assignment = find_authorized(PersonFrameworkAssignment, params.expect(:assignment_id), :request?, policy_class: EvidenceRequestPolicy)
    cap = params[:capability_stable_id]
    return render_cell_step if cap.blank?

    lvl = cell_level_ordinal or return head(:bad_request)
    render Views::Evidence::RequestForm.new(
      assignment_id: modal_assignment.id, capability_stable_id: cap, level_ordinal: lvl,
      context_block: cell_context(cap, lvl),
      suggestions: candidates_query(cap, lvl).suggestions,
      submit_url: evidence_requests_path,
      candidates_url: evidence_request_candidates_path(
        assignment_id: modal_assignment.id, capability_stable_id: cap, level_ordinal: lvl
      ),
      preselected: (Person.find_by(id: params[:requestee_id]) if params[:requestee_id].present?)
    ), layout: false
  end

  # GET /assessments/:assignment_id/evidence_request_candidates?q= — the
  # debounced typeahead results frame.
  def candidates
    @modal_assignment = find_authorized(PersonFrameworkAssignment, params.expect(:assignment_id), :request?, policy_class: EvidenceRequestPolicy)
    cap = params[:capability_stable_id]
    lvl = cell_level_ordinal or return head(:bad_request)
    render Views::Evidence::RequestCandidatesFrame.new(
      candidates: candidates_query(cap, lvl).search(params[:q]), query: params[:q].presence
    ), layout: false
  end

  # POST /evidence_requests — multi-send: one request per recipient, one shared
  # reason. Loops the single-recipient RequestEvidence op (web convenience; MCP
  # parity unchanged) and flashes a per-batch summary.
  def create
    assignment = find_authorized(PersonFrameworkAssignment, create_params[:assignment_id], :request?, policy_class: EvidenceRequestPolicy)

    sent, skipped = send_requests(assignment)
    redirect_back fallback_location: evidence_hub_path, **request_flash(sent, skipped)
  rescue ActiveRecord::RecordNotFound
    redirect_back fallback_location: evidence_hub_path, alert: "Assignment not found.", status: :see_other
  end

  # POST /evidence_requests/:id/respond — the unified modal's respond submit.
  def respond
    @evidence_request = find_authorized(EvidenceRequest, params.expect(:id), :respond?, policy_class: EvidenceRequestPolicy)

    apply_evidence_diff
    redirect_to hub_return_path, notice: "Feedback provided. Thank you!"
  end

  # POST /evidence_requests/:id/decline
  def decline
    @evidence_request = find_authorized(EvidenceRequest, params.expect(:id), :decline?, policy_class: EvidenceRequestPolicy)

    Operations::Assessments::DeclineEvidenceRequest.call(
      context: pundit_user,
      params: { request_id: evidence_request.id, reason: params.dig(:evidence_request, :reason) }
    )
    redirect_to hub_return_path, notice: "Request declined."
  end

  # POST /evidence_requests/:id/nudge — manual reminder from the requester
  def nudge
    @evidence_request = find_authorized(EvidenceRequest, params.expect(:id), :nudge?, policy_class: EvidenceRequestPolicy)

    Operations::Assessments::NudgeEvidenceRequest.call(
      context: pundit_user, params: { request_id: evidence_request.id }
    )
    redirect_to hub_return_path, notice: "Nudge sent to #{evidence_request.requestee&.name || "the requestee"}."
  end

  # DELETE /evidence_requests/:id — cancel
  def destroy
    @evidence_request = find_authorized(EvidenceRequest, params.expect(:id), :cancel?, policy_class: EvidenceRequestPolicy)

    Operations::Assessments::CancelEvidenceRequest.call(
      context: pundit_user, params: { request_id: evidence_request.id }
    )
    redirect_to hub_return_path, notice: "Request cancelled.", status: :see_other
  end

  private

  def require_person
    head :forbidden unless current_person
  end

  def evidence_request
    @evidence_request ||= EvidenceRequest.find(params.expect(:id))
  end

  def render_cell_step
    options = Evidence::FrameworkCellOptions.new(framework_id: modal_assignment.framework_id, role_id: modal_assignment.role_id)
    render Views::Evidence::RequestCellStep.new(
      form_url: evidence_request_modal_path(modal_assignment), capabilities: options.link_options,
      levels: options.level_options, current_level: modal_assignment.level&.ordinal,
      assessee: (Person.find_by(id: modal_assignment.person_id) unless modal_assignment.person_id == current_person.id),
      requestee: (Person.find_by(id: params[:requestee_id]) if params[:requestee_id].present?)
    ), layout: false
  end

  def modal_assignment
    @modal_assignment ||= PersonFrameworkAssignment.find(params.expect(:assignment_id))
  end

  # The cell level as an integer, or nil when the param is missing/malformed
  # (the modal/candidates frames can't be rendered without a real cell).
  def cell_level_ordinal
    Integer(params[:level_ordinal], exception: false)
  end

  def candidates_query(capability_stable_id, level_ordinal)
    Assessments::RequestCandidates.new(
      assignment: modal_assignment, requester_person_id: current_person.id,
      capability_stable_id:, level_ordinal:
    )
  end

  def cell_context(capability_stable_id, level_ordinal)
    Evidence::CellContextResolver.context(
      framework_id: modal_assignment.framework_id, person_id: modal_assignment.person_id,
      capability_stable_id:, level_ordinal:
    )
  end

  # Dispatch one RequestEvidence per recipient; collect the names we couldn't
  # send to (invalid id, pending dupe, etc.) for the summary flash.
  #
  # @return [Array(Integer, Array<String>)] sent count, skipped recipient labels
  def send_requests(assignment)
    cap = create_params[:capability_stable_id]
    lvl = Integer(create_params[:level_ordinal], exception: false)
    sent = 0
    skipped = []
    recipient_ids.each do |person_id|
      Operations::Assessments::RequestEvidence.call(context: pundit_user, params: {
        assignment_id: assignment.id, requestee_person_id: person_id,
        capability_stable_id: cap, level_ordinal: lvl,
        message: create_params[:message].presence, due_at: create_params[:due_at].presence
      })
      sent += 1
    rescue Operations::Base::ParameterError, PersonDevelopment::Aggregate::CommandError
      skipped << (Person.find_by(id: person_id)&.name || "someone")
    end
    [ sent, skipped ]
  end

  # De-duplicated recipient ids — `requestee_ids[]` (the multi-select form) plus
  # a legacy single `requestee_person_id` (MCP-shaped / older callers).
  def recipient_ids
    (Array(create_params[:requestee_ids]) + Array(create_params[:requestee_person_id])).map(&:presence).compact.uniq
  end

  def request_flash(sent, skipped)
    return { alert: "No requests sent — #{skipped.to_sentence} already asked or unavailable.", status: :see_other } if sent.zero?

    notice = "Feedback #{'request'.pluralize(sent)} sent to #{sent} #{'person'.pluralize(sent)}."
    notice += " Skipped #{skipped.size} (already asked or unavailable)." if skipped.any?
    { notice: notice }
  end

  def create_params
    params.expect(evidence_request: [
      :assignment_id, :requestee_person_id, :capability_stable_id, :level_ordinal, :message, :due_at,
      { requestee_ids: [] }
    ])
  end
end
