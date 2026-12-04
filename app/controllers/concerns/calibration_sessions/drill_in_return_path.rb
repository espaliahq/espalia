# frozen_string_literal: true

# Rebuilds the drill-in URL an outcome POST (⚑ flag / revisit request) came
# from, so recording an outcome returns the room to the screen it was
# reading — which pane, the opened person, the drawer pins, the wall's
# filters, the grid's rater filter — rather than resetting it mid-conversation.
#
# The forms supply this state as hidden fields
# (`DrillInView#state_passthrough_fields`); everything here is untrusted
# query input, so each value is coerced to a scalar before it reaches a
# route helper (an array/hash `pins` otherwise raises out of the action).
module CalibrationSessions::DrillInReturnPath
  extend ActiveSupport::Concern
  include PlainParam

  private

  # @param session_record [CalibrationSession]
  # @param person_id [String, nil] the person card to re-open
  # @param extra [Hash] additional query params (e.g. forcing the log panel open)
  # @return [String] the session itself when no capability is named
  #   (the illustration flag doesn't require one)
  def drill_in_return_path(session_record, person_id: nil, extra: {})
    capability_stable_id = plain_param(:capability_stable_id)
    return calibration_session_path(session_record, extra) unless capability_stable_id

    query = extra.merge(
      person: (person_id if person_id.is_a?(String)).presence,
      pins: Array.wrap(params[:pins]).grep(String).select(&:present?).presence,
      view: params[:view].presence_in(CalibrationSessions::CapabilitiesController::VIEWS),
      wall_level: plain_param(:wall_level),
      wall_valence: params[:wall_valence].presence_in(EvidenceLink::VALENCES),
      wall_rater: plain_param(:wall_rater),
      rater: plain_param(:rater),
      # The focused strip level survives an outcome POST; the open form
      # (person_action) deliberately does NOT — the submit finished it.
      person_level: plain_param(:person_level)
    ).compact

    calibration_session_capability_path(session_record, capability_stable_id, query)
  end
end
