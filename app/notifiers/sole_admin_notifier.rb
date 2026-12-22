# frozen_string_literal: true

# Tells an organisation's only admin that no one else can manage it, once
# each time that becomes true ({HrisSyncIssue.check_one_admin}). It names the
# organisation and no one else.
class SoleAdminNotifier < ApplicationNotifier
  notifies :sole_admin

  notification_methods do
    # @return [String]
    def inbox_title = "You're the only admin of #{params[:tenant_name]}"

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
  end
end
