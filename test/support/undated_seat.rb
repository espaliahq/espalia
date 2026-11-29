# frozen_string_literal: true

# Writes a seat as the plan held one before a target start was required
# ([#475](https://github.com/espaliahq/espalia/issues/475)): the PositionSet
# goes straight to the plan, past SetPosition's checks. Called as SetPosition
# is, for tests about how an undated seat behaves.
#
# It skips SetPosition's authorisation and its see-pay check on cost centre,
# so never use it to set up a pay or permission test: those drive the real
# write path.
class UndatedSeat
  FIELDS = %i[role_id level_id unit_id fte basis cost_centre hiring_status target_start].freeze

  # @param context [AuthorizationContext]
  # @param params [Hash] SetPosition's
  # @return [Hash] `{ plan_id, scenario_id, position_id }`
  def self.call(context:, params:)
    params = params.to_h.symbolize_keys
    position_id = params[:position_id] || SecureRandom.uuid_v7
    TeamPlanning::CommandHandler.new(actor: context)
                                .set_change(params[:plan_id], TeamPlanning::Events::PositionSet, scenario_id: params[:scenario_id],
                                                                                                 subject_id: position_id, end_state: params.slice(*FIELDS), note: params[:note])
    { plan_id: params[:plan_id], scenario_id: params[:scenario_id], position_id: }
  end
end
