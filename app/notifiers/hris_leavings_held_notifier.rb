# frozen_string_literal: true

# Tells a tenant's admins, once per hold, that the absence brake held an HRIS
# sync back, by counts alone. Notifications are global to the user, so the
# link to the HRIS page shows only while the reader is in the held tenant.
# The Slack message names the held tenant and carries no button: its link
# would open whichever tenant the reader is signed in to.
class HrisLeavingsHeldNotifier < ApplicationNotifier
  notifies :hris_leavings_held

  # @param issue [HrisSyncIssue] a leavings_held issue
  # @param options [Hash] passed to Noticed's deliver
  # @return [Noticed::Event]
  def self.notify(issue, **options)
    with(**params_for(issue)).deliver(admins_of(issue.tenant_id), **options)
  end

  # A notice still waiting for its delivery job, brought up to the hold as it
  # stands and the tenant's admins as they are ({ApplicationNotifier.refresh}).
  #
  # @param event [HrisLeavingsHeldNotifier]
  # @param issue [HrisSyncIssue] the leavings_held issue it tells of
  # @return [HrisLeavingsHeldNotifier]
  def self.refresh_for(event, issue)
    refresh(event, params: params_for(issue), recipients: admins_of(issue.tenant_id))
  end

  def self.params_for(issue)
    { tenant_id: issue.tenant_id, provider: issue.provider, hold_id: issue.id,
      counts: issue.counts.slice(*HrisSyncIssue::HELD_COUNTS, "returned_nobody"),
      first_seen_on: issue.first_seen_on.iso8601, confirmable: issue.confirmable? }
  end
  private_class_method :params_for

  # Named by the issue's tenant: delivery runs after commit, when any tenant or none may be current.
  def self.admins_of(tenant_id)
    ActsAsTenant.without_tenant do
      User.where(id: TenantUser.admitted_admins.where(tenant_id:).select(:user_id)).to_a
    end
  end
  private_class_method :admins_of

  notification_methods do
    def inbox_title = "The HRIS sync held back leavers"

    def inbox_body
      [ held.held_counts_sentence, remedy, (switch_hint unless in_held_tenant?) ].compact.join(" ")
    end

    def inbox_url
      routes = Rails.application.routes.url_helpers
      in_held_tenant? ? routes.tenant_integration_path("hris") : routes.notifications_path
    end

    # @return [String]
    def slack_title = [ inbox_title, tenant_name ].compact.join(" in ")

    # A Slack reader can't switch organisation from the message.
    #
    # @return [String]
    def slack_body = [ held.held_counts_sentence, remedy ].compact.join(" ")

    def slack_url = nil

    # The Slack message waits for its delay, or for a late hand-over, and by
    # then the hold may have cleared or this reader may no longer be an admin here.
    #
    # @param channel [Symbol]
    # @return [Boolean]
    def escalate_external?(channel) = super && still_held? && still_admin?

    # @return [Boolean] whether the hold this notice told of still stands
    def still_held?
      ActsAsTenant.without_tenant { HrisSyncIssue.exists?(id: params[:hold_id], kind: "leavings_held") }
    end

    # @return [Boolean] whether the reader is still an admitted admin of the held tenant
    def still_admin?
      ActsAsTenant.without_tenant { TenantUser.admitted_admins.exists?(tenant_id: params[:tenant_id], user_id: recipient.id) }
    end

    private

    def held = HrisSyncIssue.new(provider: params[:provider], counts: params[:counts])

    def remedy
      return "Check the HRIS connection; leavings from an empty response can't be let through." if held.returned_nobody?

      "An admin can let these leavings through once from the HRIS page." if params[:confirmable]
    end

    def in_held_tenant? = ActsAsTenant.current_tenant&.id == params[:tenant_id]

    def switch_hint
      "Switch to #{tenant_name} to see it." if tenant_name
    end

    def tenant_name
      ActsAsTenant.without_tenant do
        Tenant.find_by(id: params[:tenant_id])&.name if TenantUser.admitted.exists?(tenant_id: params[:tenant_id], user_id: recipient.id)
      end
    end
  end
end
