# frozen_string_literal: true

# The decline dialog for one open incoming request, opened by the card's
# "Decline request" button. Embedded in the hub's `modal` controller beside the
# shared evidence modal, so its trigger names it by id.
class Views::Evidence::DeclineRequestModal < Views::Base
  include Phlex::Rails::Helpers::FormWith

  # @param request [EvidenceRequest]
  def initialize(request:)
    @request = request
  end

  # @param request [EvidenceRequest]
  # @return [String] DOM id of the request's decline dialog
  def self.dom_id_for(request)
    "decline-request-modal-#{request.id}"
  end

  def view_template
    render Components::Kit::Modal.new(id: self.class.dom_id_for(@request), title: "Decline request",
                                      standalone: false, dirty_guard: "Discard your decline reason?") do |modal|
      modal.body { decline_form }
    end
  end

  private

  def decline_form
    form_with(url: decline_evidence_request_path(@request), method: :post, scope: :evidence_request, class: "space-y-4") do |f|
      div do
        f.label(:reason, "Reason for declining (optional)", for: reason_id,
                class: "block text-xs font-medium text-muted mb-1")
        f.text_area(:reason, id: reason_id, rows: 4, class: Components::Kit::Field::TEXTAREA)
        p(class: "mt-1 text-xs text-muted", data: { testid: "decline-audience" }) { audience }
      end
      div(class: "flex items-center justify-end gap-2") do
        render Components::Kit::Button.new(variant: :outline, touch: true, data: { action: "modal#close" }) { "Cancel" }
        f.submit("Decline request", class: Components::Kit::Button.classes(tone: :brand, touch: true))
      end
    end
  end

  # A request someone made about themselves also opens to their manager line
  # (EvidenceRequestPolicy#show?).
  def audience
    name = @request.requester&.name
    unless @request.requested_by_id == @request.person_id && @request.assessee&.manager_id.present?
      return "#{name || "The requester"} will see your reason."
    end

    name ? "#{name} and #{name}'s managers will see your reason." : "The requester and their managers will see your reason."
  end

  def reason_id
    "decline-reason-#{@request.id}"
  end
end
