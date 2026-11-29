# frozen_string_literal: true

# The navbar bell's signal: only the account it belongs to, while that account
# still holds a membership (the rule the connection applies when it opens).
class Live::NotificationsChannel < Live::Channel
  private

  def part_count = 1

  def entitled?
    @parts.first == listener.to_gid_param && ActsAsTenant.without_tenant { listener.tenants.exists? }
  end
end
