# frozen_string_literal: true

require "test_helper"

class Views::Evidence::ModalFormVisibilityNoteTest < ActiveSupport::TestCase
  def view_context
    @view_context ||= ApplicationController.new
      .tap { |controller| controller.request = ActionDispatch::TestRequest.create }
      .view_context
  end

  should "start the audience sentence with a capital when the assessee has no name to show" do
    request = EvidenceRequest.new(requestee_person_id: SecureRandom.uuid_v7, person_id: SecureRandom.uuid_v7)
    form = Views::Evidence::ModalForm.new(mode: :respond, assignment_id: SecureRandom.uuid_v7, content_editable: true,
                                          context_block: {}, request: request,
                                          seed_cell: { capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 2 })
    note = Nokogiri::HTML5.fragment(view_context.render(form)).at_css("[data-testid='visibility-note']")

    assert_equal "Your feedback will be added to the assessee's assessment. " \
                 "The assessee, their managers or their delegates and workspace admins can read it.", note.text.strip
  end
end
