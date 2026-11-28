# frozen_string_literal: true

# Opens a live-update connection only for a signed-in account that belongs to a tenant: the
# rule ApplicationController applies to pages, on the other transport.
class ApplicationCable::Connection < ActionCable::Connection::Base
  identified_by :current_user

  # Closes the open connections of every listed account that no longer holds a
  # membership; the rule in {#connect} then refuses the reconnect. Call it after
  # the commit that removed the membership. A failure is logged and swallowed,
  # since the change it follows has already happened.
  #
  # @param user_ids [Array<String>]
  # @return [void]
  def self.disconnect_nonmembers(user_ids)
    ActsAsTenant.without_tenant { User.where(id: user_ids).where.missing(:tenant_users).to_a }.each do |user|
      ActionCable.server.remote_connections.where(current_user: user).disconnect
    end
  rescue => e
    Rails.logger.warn("[#{name}] Disconnect failed: #{e.class}")
  end

  # @return [void]
  def connect
    self.current_user = member_account || reject_unauthorized_connection
  end

  private

  def member_account
    user = env["warden"]&.user(:user)
    user if user && ActsAsTenant.without_tenant { user.tenants.exists? }
  end
end
