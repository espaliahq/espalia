# frozen_string_literal: true

# An admin's word that the HRIS sync the absence brake held may mark its
# people as left, once ({HrisLeavingsConfirmation}). It binds to the hold the
# admin read, by its id and counts, so a hold that changed since is refused.
#
# Approval is :in_app: the leavings end sign-in and memberships, so an agent
# cannot let them through on a hold nobody read. Only an admin of this
# organisation may give it: the predicate that guards the HRIS connection
# passes a global admin with no membership, so an admitted one is required too.
class Operations::Integrations::ConfirmHrisLeavings < Operations::Base
  CHANGED = "The hold has changed since you read it: read it again"
  NOTHING_HELD = "No HRIS sync is held, so there is nothing to let through"
  RETURNED_NOBODY = "The HRIS returned nobody, so no leaving can be let through: check the HRIS connection"
  NOT_CONFIGURED = "The HRIS sync is not configured"

  description "Let the leavings one held HRIS sync would write through the absence brake, once. Read " \
              "integrations_hris_sync_issues first. Pass its leavings_held hold_id, would_leave and " \
              "employed. A hold that has changed since is refused, as is one the HRIS returned nobody " \
              "for. The next sync marks those people as left: they lose sign-in and MCP access, are " \
              "withdrawn from cycles and unassigned from frameworks, and their team memberships end. " \
              "Asking again for the same hold returns the confirmation already given. Admins only."
  category :write
  approval :in_app

  parameter :hold_id, String, required: true, allow_blank: false
  parameter :confirm_would_leave, Integer, required: true
  parameter :confirm_employed, Integer, required: true

  def policy_check
    authorize :integrations, :confirm_hris_leavings?
    raise Pundit::NotAuthorizedError, "an admitted membership is required" unless context.reread.tenant_user
  end

  # @return [Hash] the confirmation, and that a sync is queued
  # @raise [Operations::Base::ParameterError]
  def perform
    tenant = Tenant.current!
    raise ParameterError, NOT_CONFIGURED unless tenant.hris_config.configured?(tenant)

    refusal = Hris::SyncRefused.for(tenant)
    raise ParameterError, refusal.message if refusal

    confirmation, created = confirm
    HrisSyncJob.perform_later(tenant) if created
    { confirmation: confirmation_payload(confirmation), sync: "queued" }
  end

  private

  def confirm
    HrisLeavingsConfirmation.transaction do
      hold = HrisSyncIssue.where(kind: "leavings_held").lock.first or raise ParameterError, NOTHING_HELD
      raise ParameterError, CHANGED unless matches?(hold)
      raise ParameterError, RETURNED_NOBODY if hold.returned_nobody?

      HrisLeavingsConfirmation.confirm!(hold, user_id: context.user.id)
    end
  end

  def matches?(hold)
    hold.id == params[:hold_id] && hold.counts["would_leave"] == params[:confirm_would_leave] &&
      hold.counts["employed"] == params[:confirm_employed]
  end

  def confirmation_payload(confirmation)
    { id: confirmation.id, confirmed_at: confirmation.confirmed_at.iso8601, confirmed_by: confirmation.confirmed_by }
  end
end
