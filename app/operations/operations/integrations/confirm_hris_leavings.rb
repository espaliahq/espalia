# frozen_string_literal: true

# An admin's word that the HRIS sync the absence brake held may mark its
# people as left, once ({HrisLeavingsConfirmation}). It binds to the hold the
# admin read, by its id, its four counts, the day it was first held and the
# version of the people it counts ({HrisSyncIssue#held_version}), so a hold
# whose counts or people have changed since is refused. A hold cleared and
# held again is a new row, with a new id and first day.
#
# Approval is :in_app: the leavings end sign-in and memberships, so an agent
# cannot let them through on a hold nobody read. An admin of this
# organisation may give it, from the HRIS page or through MCP. A platform
# admin may give it from the HRIS page, which they reach without a membership.
class Operations::Integrations::ConfirmHrisLeavings < Operations::Base
  CHANGED = "The hold has changed since you read it: read it again and confirm what it now shows"
  NOTHING_HELD = "No HRIS sync is held, so there is nothing to let through"
  RETURNED_NOBODY = "The HRIS returned nobody, so no leaving can be let through: check the HRIS connection"
  NOT_CONFIGURED = "The HRIS sync is not configured"
  RECORDED_BEFORE = "This hold was recorded before it could be confirmed; the next sync will record it again."
  FELL_SHORT = "A sync let this hold's leavings through and couldn't write all of them; the next sync weighs the rest again, and you can confirm then."
  ALREADY_CONFIRMED = "This hold was already confirmed, so no new sync was queued"
  NOT_AN_ADMIN = "Only an admin of this organisation, or a platform admin, may confirm"

  description "Let the leavings one held HRIS sync would write through the absence brake, once. Read " \
              "integrations_hris_sync_issues first. Pass its leavings_held hold_id, would_leave, employed, " \
              "missing, inactive and first_seen_on, and its held_version as confirm_held_version. The call " \
              "must carry the held_version the read returned. A hold whose counts, first day or people have " \
              "changed since, or a call with no held_version, is refused with \"#{CHANGED}\". So is one the " \
              "HRIS returned nobody for, one recorded before it could be confirmed, or one whose confirmed " \
              "sync couldn't write all its leavings, until the next sync " \
              "records it again. The next sync marks those people as left if the HRIS still shows the same people " \
              "leaving, in the same counts, whatever its employed total: " \
              "they lose sign-in and MCP access, are withdrawn from cycles and unassigned from frameworks, " \
              "and their team memberships end. If the HRIS later shows them employed, they come back without " \
              "their teams. They rejoin an open cycle only in the framework their job title maps to. " \
              "Asking again for the same hold returns the confirmation already given and queues no new sync. " \
              "An admin of this organisation may give it."
  category :destructive
  approval :in_app

  parameter :hold_id, String, required: true, allow_blank: false
  parameter :confirm_would_leave, Integer, required: true
  parameter :confirm_employed, Integer, required: true
  parameter :confirm_missing, Integer, required: true
  parameter :confirm_inactive, Integer, required: true
  parameter :confirm_first_seen_on, String, required: true, schema: Operations::OrgGraph::DateParameter::DATE_SCHEMA
  # Optional in the schema, so a call without it is refused in the same words as a wrong one.
  parameter :confirm_held_version, String

  def policy_check
    authorize :integrations, :confirm_hris_leavings?
    raise Pundit::NotAuthorizedError, NOT_AN_ADMIN unless IntegrationsPolicy.hris_leavings_confirmer(context)
  end

  # @return [Hash] the confirmation, and whether this call queued a sync
  # @raise [Operations::Base::ParameterError]
  def perform
    tenant = Tenant.current!
    raise ParameterError, NOT_CONFIGURED unless tenant.hris_config.configured?(tenant)

    refusal = Hris::SyncRefused.for(tenant)
    raise ParameterError, refusal.message if refusal

    confirmation, created = confirm
    payload = { confirmation: confirmation_payload(confirmation) }
    return payload.merge(sync: "already_confirmed", message: ALREADY_CONFIRMED) unless created

    # Through MCP this runs inside the approval's transaction, and the queue has its own database.
    ActiveRecord.after_all_transactions_commit { queue_sync(tenant) }
    payload.merge(sync: "queued")
  end

  private

  # The confirmation stands either way, so a refused enqueue only waits for
  # the next scheduled sync, or Sync now; the log says so.
  def queue_sync(tenant)
    job = HrisSyncJob.perform_later(tenant)
    return if job

    Rails.logger.error("[Hris] Leavings confirmed for tenant #{tenant.id}, but the sync job was not queued; " \
                       "the next scheduled sync, or Sync now, applies the confirmation")
  end

  def confirm
    HrisLeavingsConfirmation.transaction do
      hold = HrisSyncIssue.where(tenant: Tenant.current!, kind: "leavings_held").lock.first or
        raise ParameterError, NOTHING_HELD
      raise ParameterError, CHANGED unless matches?(hold)
      raise ParameterError, RETURNED_NOBODY if hold.returned_nobody?
      raise ParameterError, FELL_SHORT if hold.shortfall_of
      raise ParameterError, RECORDED_BEFORE unless hold.confirmable?
      raise ParameterError, CHANGED unless shows_same_people?(hold)

      confirmer = IntegrationsPolicy.hris_leavings_confirmer(context) or raise Pundit::NotAuthorizedError, NOT_AN_ADMIN
      HrisLeavingsConfirmation.confirm!(hold, user_id: context.user.id, as_platform_admin: confirmer.tenant_user.nil?)
    end
  end

  def matches?(hold)
    hold.id == params[:hold_id] && hold.first_seen_on.iso8601 == params[:confirm_first_seen_on] &&
      HrisSyncIssue::HELD_COUNTS.all? { hold.counts[it] == params[:"confirm_#{it}"] }
  end

  # The counts can match over another set of people, so only the version the read returned proves which set it was.
  def shows_same_people?(hold)
    return false unless hold.held_version.present?

    ActiveSupport::SecurityUtils.secure_compare(hold.held_version.to_s, params[:confirm_held_version].to_s)
  end

  def confirmation_payload(confirmation)
    { id: confirmation.id, confirmed_at: confirmation.confirmed_at.utc.iso8601, confirmed_by: confirmation.confirmed_by }
  end
end
