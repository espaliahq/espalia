# frozen_string_literal: true

require "test_helper"

class Views::Plans::PositionFormTest < ActiveSupport::TestCase
  PAYMENTS = "01a1da48-c64a-7529-af90-0f97e41cdab0"
  RETIRED = "01a1da48-c64a-7529-af90-0f97e41cdab1"

  def render_form(unit_id)
    controller = ApplicationController.new
    controller.request = ActionDispatch::TestRequest.create
    form = Views::Plans::PositionForm.new(mode: :edit, scenario_id: "q1", scenario_name: "Q1", units: [ [ { id: PAYMENTS, name: "Payments" }, [] ] ],
                                          roles: [], values: { unit_id: })
    Nokogiri::HTML5.fragment(controller.view_context.render(form))
  end

  should "keep a live unit chosen and say nothing more" do
    html = render_form(PAYMENTS)
    select = html.at_css("select[name='position[unit_id]']")

    assert_equal PAYMENTS, select.at_css("option[selected]")["value"]
    assert html.at_css("[data-position-form-target=retired]").key?("hidden")
    assert_nil select["aria-describedby"]
  end

  should "ask for a live unit when the position's own unit is retired" do
    html = render_form(RETIRED)
    select = html.at_css("select[name='position[unit_id]']")
    note = html.at_css("[data-position-form-target=retired]")

    assert select.key?("required")
    assert_equal "", select.at_css("option[selected]")["value"]
    assert_not note.key?("hidden")
    assert_equal note["id"], select["aria-describedby"]
  end
end
