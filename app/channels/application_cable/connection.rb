# frozen_string_literal: true

# Opens a live-update connection only for a signed-in account that belongs to a tenant: the
# rule ApplicationController applies to pages, on the other transport.
class ApplicationCable::Connection < ActionCable::Connection::Base
  identified_by :current_user

  # Closes the open connections of every listed account that no longer holds an
  # admitted membership, or no longer exists; the rule in {#connect} then refuses the
  # reconnect. Call it after
  # the commit that removed the membership. A failure is logged and swallowed,
  # since the change it follows has already happened.
  #
  # @param user_ids [Array<String>]
  # @return [void]
  def self.disconnect_nonmembers(user_ids)
    ids = user_ids.compact.uniq
    members = ActsAsTenant.without_tenant { TenantUser.admitted.where(user_id: ids).distinct.pluck(:user_id) }
    disconnect(ids - members)
  rescue => e
    Rails.logger.warn("[#{name}] Disconnect failed: #{e.class}")
  end

  # Closes the open connections of every listed account; the rule in
  # {#connect} decides whether each may reconnect. Call it after the commit
  # that changed the account. A failure is logged and swallowed for that
  # account alone, since the change it follows has already happened.
  #
  # @param user_ids [Array<String>]
  # @return [void]
  def self.disconnect(user_ids)
    user_ids.each do |user_id|
      ActionCable.server.remote_connections.where(current_user: User.new(id: user_id)).disconnect
    rescue => e
      Rails.logger.warn("[#{name}] Disconnect failed: #{e.class}")
    end
  end

  # @return [void]
  def connect
    self.current_user = member_account || reject_unauthorized_connection
  end

  private

  def member_account
    # Devise throws when it refuses a session (an inactive account); there is no Warden catch here.
    user = catch(:warden) { env["warden"]&.user(:user) }
    user if user.is_a?(User) && ActsAsTenant.without_tenant { user.tenants.exists? }
  end
end
