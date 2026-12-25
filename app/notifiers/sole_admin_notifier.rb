# frozen_string_literal: true

# Tells an organisation's only admin that no one else can manage it, once
# each time that becomes true ({HrisSyncIssue.check_one_admin}). It names the
# organisation and no one else, and reads its name when shown: the
# `tenant_name` param it still stores is for an earlier release.
class SoleAdminNotifier < ApplicationNotifier
  notifies :sole_admin

  notification_methods do
    # @return [String]
    def inbox_title = tenant_name ? "You're the only admin of #{tenant_name}" : "You're the only admin of an organisation"

    # @return [String]
    def inbox_body
      "While you're away, no one else can manage its members or settings. Make another member an admin."
    end

    # The link names no organisation, so it shows only to a reader already in
    # this one.
    #
    # @return [String, nil] nil outside this organisation
    def inbox_url
      "/tenant/users" if ActsAsTenant.current_tenant&.id == params[:tenant_id]
    end

    # A Slack reader may be signed in to another organisation, where the link
    # would open its members page instead.
    #
    # @return [nil]
    def slack_url = nil

    # The Slack message waits for its delay, and by then someone may have
    # been made an admin, or this reader demoted.
    #
    # @param channel [Symbol]
    # @return [Boolean]
    def escalate_external?(channel) = super && still_sole_admin?

    # @return [Boolean] whether the reader is still this organisation's only
    #   admitted admin; false once the organisation is gone
    def still_sole_admin?
      tenant = ActsAsTenant.without_tenant { Tenant.find_by(id: params[:tenant_id]) }
      tenant.present? && ActsAsTenant.with_tenant(tenant) { TenantUser.sole_admin&.user_id == recipient.id }
    end

    # A reader the organisation no longer admits doesn't learn its name, nor
    # a new one given after they left.
    #
    # @return [String, nil] nil once the organisation is gone or no longer admits the reader
    def tenant_name
      ActsAsTenant.without_tenant do
        Tenant.find_by(id: params[:tenant_id])&.name if TenantUser.admitted.exists?(tenant_id: params[:tenant_id], user_id: recipient.id)
      end
    end
  end
end
