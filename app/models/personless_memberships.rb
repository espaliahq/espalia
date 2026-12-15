# frozen_string_literal: true

# A tenant's memberships with no person whose login carries a given address.
# The address is all that ties such a login to anyone, so when it is erased
# (OrgGraph::Forgetting) or moves off its person (LoginFollowsAddress), the
# memberships end the way a forgotten person's own do.
#
# @example
#   PersonlessMemberships.new(tenant).end!("pat@example.com", locked_logins)
class PersonlessMemberships
  # A login carrying the address joined the tenant after the caller locked
  # the logins, so it can't be locked in order now.
  class LoginAppeared < StandardError; end

  # @param tenant [Tenant]
  def initialize(tenant)
    @tenant = tenant
  end

  # @param address [String, nil]
  # @return [ActiveRecord::Relation<TenantUser>]
  def carrying(address)
    return TenantUser.none if address.blank?

    TenantUser.unscoped.where(tenant_id: @tenant.id, forgotten_at: nil, person_id: nil).where.not(user_id: nil)
      .where(user_id: User.where("LOWER(email) = ?", address.downcase).select(:id))
  end

  # Takes the grants lock, then reads them again and ends them, so no link
  # can land on one meanwhile. The caller must already hold their logins'
  # {User::CREDENTIALS_LOCK}, as logins are locked before the grants. An
  # admin among them may leave the tenant none, which the no_admin issue
  # reports; it never holds the caller off. Only an admin's ending runs the
  # admin checks: ending a non-admin's leaves the admitted admins, and the
  # members with a person, as they were.
  #
  # @param address [String, nil]
  # @param locked [Array<User>] the logins the caller locked
  # @param now [Time]
  # @return [Array<String>] the logins whose membership ended
  # @raise [LoginAppeared] when one of them has a login the caller didn't lock
  # @raise [User::NoTransaction] outside a transaction
  def end!(address, locked, now: Time.current)
    raise User::NoTransaction, "end! must run inside a transaction" unless TenantUser.connection.current_transaction.joinable?

    ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.hold }
    memberships = TenantUser.uncached { carrying(address).pluck(:id, :user_id, :role) }
    logins = memberships.map(&:second)
    raise LoginAppeared unless (logins - locked.map(&:id)).empty?
    return [] if memberships.empty?

    TenantUser.unscoped.where(id: memberships.map(&:first))
      .update_all(user_id: nil, slack_user_id: nil, forgotten_at: now, updated_at: now)
    locked.select { logins.include?(it.id) }.each { close_login(it) }
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.check_no_admin } if memberships.any? { it.third == "admin" }
    ActiveRecord.after_all_transactions_commit { ApplicationCable::Connection.disconnect_nonmembers(logins) }
    logins
  end

  # A login that is still a member of another tenant, or a global admin,
  # keeps its password, address and sessions and loses only this tenant's MCP
  # access. Any other login gets new credentials and a cleared address.
  #
  # @param account [User] locked by the caller
  # @return [void]
  def close_login(account)
    if account.global_admin? || member_elsewhere?(account)
      account.end_mcp_access!(tenant: @tenant)
    else
      account.clear_identity!
    end
  end

  private

  # Does the login still belong anywhere else, left or not? A login that left
  # another tenant keeps its password, so it can sign in there on return.
  def member_elsewhere?(account)
    ActsAsTenant.without_tenant { account.tenants_including_left.where.not(id: @tenant.id).exists? }
  end
end
