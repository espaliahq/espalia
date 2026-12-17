# frozen_string_literal: true

# The HRIS page's confirmation that one held sync may mark its people as
# left, through the same Operation as the MCP tool.
class Tenant::HrisLeavingsConfirmationsController < ApplicationController
  FIELDS = %i[hold_id would_leave employed missing inactive first_seen_on held_version].freeze

  # POST /tenant/integrations/hris/leavings_confirmation
  def create
    authorize :integrations, :confirm_hris_leavings?

    confirmed = confirm_params
    result = Operations::Integrations::ConfirmHrisLeavings.call(context: pundit_user, params: confirmed)
    redirect_to tenant_integration_path("hris"), notice: confirmed_notice(result, confirmed[:confirm_would_leave]),
                                                 status: :see_other
  rescue Operations::Base::ParameterError => e
    redirect_to tenant_integration_path("hris"), alert: "Nothing was confirmed: #{e.message.delete_suffix('.')}.",
                                                 status: :see_other
  end

  private

  # A blank count stays blank, so the Operation refuses it rather than read it as zero.
  def confirm_params
    form = params.expect(hris_leavings_confirmation: FIELDS)
    counts = HrisSyncIssue::HELD_COUNTS.to_h { [ :"confirm_#{it}", Integer(form[it], 10, exception: false) ] }
    { hold_id: form[:hold_id].to_s, confirm_first_seen_on: form[:first_seen_on].to_s,
      confirm_held_version: form[:held_version].to_s, **counts }
  end

  # The Operation confirmed only a hold whose count matched, so the form's count is the hold's.
  def confirmed_notice(result, would_leave)
    return "#{result[:message]}." if result[:sync] == "already_confirmed"

    provider = HrisConfig.provider_label(HrisLeavingsConfirmation.find(result.dig(:confirmation, :id)).provider)
    "Confirmed. A sync is queued. It marks #{would_leave == 1 ? 'this person' : "these #{would_leave} people"} " \
      "as left if #{provider} still shows the same people."
  end
end
