# frozen_string_literal: true

# Shown in place of the respond form when the request can no longer be
# answered, so nobody writes a response the save would refuse.
class Views::Evidence::ModalRefusal < Views::Base
  REASONS = {
    "responded" => "It has already been answered.",
    "declined" => "It was declined.",
    "cancelled" => "It was cancelled.",
    "closed" => "It was closed."
  }.freeze

  # @param request [EvidenceRequest] a request that is not open
  def initialize(request:)
    @request = request
  end

  def view_template
    turbo_frame_tag("evidence-modal") do
      div(class: "p-5", data: { testid: "evidence-modal-refusal" }) do
        div(class: "flex items-center justify-between mb-3") do
          h2(class: "text-base font-semibold text-default") { "This request can't be answered" }
          render Components::Kit::Button.new(variant: :ghost, icon: true, aria_label: "Close",
                                             data: { action: "modal#close" }) { "×" }
        end
        p(class: "text-sm text-muted") { reason }
        div(class: "flex justify-end pt-4") do
          render Components::Kit::Button.new(variant: :outline, touch: true, data: { action: "modal#close" }) { "Close" }
        end
      end
    end
  end

  private

  # Forgetting a person closes their requests whatever each row says, so
  # nothing more of what happened to one is told.
  def reason
    return REASONS["closed"] if @request.assessee&.forgotten?

    REASONS.fetch(@request.status, REASONS["closed"])
  end
end
