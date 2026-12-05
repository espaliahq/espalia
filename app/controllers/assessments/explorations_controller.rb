# frozen_string_literal: true

# Declares an exploration of the role and level the page is read through
# (ADR-22) — "Keep exploring this" from the assessee, "Share with Alex" from
# the manager or a rating delegate. Dispatches the shared
# {Operations::Assessments::StartExploration}, so the web and MCP apply the
# same rules, and returns to the lens.
class Assessments::ExplorationsController < ApplicationController
  include Assessments::ExplorationActions

  # POST /assessments/:assessment_id/explorations
  def create
    authorize @assignment, :start_exploration?

    result = Operations::Assessments::StartExploration.call(
      context: pundit_user,
      params: { assignment_id: @assignment.id, as_role_id: params[:as_role].then { it.is_a?(String) ? it.presence : it },
                as_level_ordinal: params[:as_level].then { it.is_a?(String) ? it.presence&.to_i : it }, note: params[:note] }.compact
    )
    label = "#{result.dig(:target, :role_name)} · #{result.dig(:target, :code)}"
    told = other_party_name
    notice = if @assignment.person_id == current_person.id
      told ? "You're exploring #{label} — #{told} can see it now." : "You're exploring #{label}."
    else
      "Shared #{label} with #{told} as an exploration."
    end
    redirect_to lens_assessment_path, notice: notice
  rescue Operations::Base::ParameterError => e
    redirect_to lens_assessment_path, alert: e.message
  end
end
