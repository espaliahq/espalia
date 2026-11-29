# frozen_string_literal: true

# Opens a live-update connection only for a signed-in account that belongs to a tenant: the
# rule ApplicationController applies to pages, on the other transport.
class ApplicationCable::Connection < ActionCable::Connection::Base
  identified_by :current_user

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
