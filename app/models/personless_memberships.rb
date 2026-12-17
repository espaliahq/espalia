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
  # reports; it never holds the caller off.
  #
  # @param address [String, nil]
  # @param locked [Array<User>] the logins the caller locked
  # @param now [Time]
  # @return [Array<String>] the logins whose membership ended
  # @raise [LoginAppeared] when one of them has a login the caller didn't lock
  # @raise [User::NoTransaction] outside a transaction
  def end!(address, locked, now: Time.current)
    memberships = held { carrying(address) }
    logins = memberships.map(&:second)
    raise LoginAppeared unless (logins - locked.map(&:id)).empty?

    retire(memberships, now) { locked.select { logins.include?(it.id) }.each { close_login(it) } }
  end

  # Ends those of the given memberships here that still have no person. A
  # login moving off an address a leaver here holds ends them as it moves, so
  # the move doesn't admit it here again ({User#replace_credentials!}). The
  # caller must already hold the login's {User::CREDENTIALS_LOCK}.
  #
  # @param ids [Array<String>] TenantUser ids
  # @param now [Time]
  # @return [Array<String>] the logins whose membership ended
  # @raise [User::NoTransaction] outside a transaction
  def end_refused!(ids, now: Time.current)
    retire(held { TenantUser.unscoped.where(id: ids, tenant_id: @tenant.id, forgotten_at: nil, person_id: nil) }, now)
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

  def held
    raise User::NoTransaction, "memberships must end inside a transaction" unless TenantUser.connection.current_transaction.joinable?

    ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.hold }
    TenantUser.uncached { yield.pluck(:id, :user_id, :role) }
  end

  def retire(memberships, now)
    return [] if memberships.empty?

    logins = memberships.map(&:second)
    TenantUser.unscoped.where(id: memberships.map(&:first))
      .update_all(user_id: nil, slack_user_id: nil, forgotten_at: now, updated_at: now)
    yield if block_given?
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.check_no_admin } if memberships.any? { it.third == "admin" }
    ActiveRecord.after_all_transactions_commit { ApplicationCable::Connection.disconnect_nonmembers(logins) }
    logins
  end

  # Does the login still belong anywhere else, left or not? A login that left
  # another tenant keeps its password, so it can sign in there on return.
  def member_elsewhere?(account)
    ActsAsTenant.without_tenant { account.tenants_including_left.where.not(id: @tenant.id).exists? }
  end
end
