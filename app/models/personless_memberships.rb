# frozen_string_literal: true

# A tenant's memberships with no person whose login carries a given address.
# The address is all that ties such a login to anyone, so when it is erased
# (OrgGraph::Forgetting) or moves off its person (LoginFollowsAddress), the
# memberships end the way a forgotten person's own do. When the login itself
# moves off an address someone here holds, its memberships are tied to that
# person instead ({#tie_moved!}).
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
  # @param tied_to [String, nil] a person whose tied memberships count too
  # @return [ActiveRecord::Relation<TenantUser>]
  def carrying(address, tied_to: nil)
    by_address = address.blank? ? live.none : live.where(user_id: User.where("LOWER(email) = ?", address.downcase).select(:id))
    tied_to ? by_address.or(tied(tied_to)) : by_address
  end

  # Takes the grants lock, then reads them again and ends them, so no link
  # can land on one meanwhile. The caller must already hold their logins'
  # {User::CREDENTIALS_LOCK}, as logins are locked before the grants. An
  # admin among them may leave the tenant none, which the no_admin issue
  # reports; it never holds the caller off. Only an admin's ending runs the
  # admin checks here; the daily run checks every tenant after a non-admin's.
  #
  # @param address [String, nil]
  # @param locked [Array<User>] the logins the caller locked
  # @param tied_to [String, nil] a person whose tied memberships end too
  # @param now [Time]
  # @return [Array<String>] the logins whose membership ended
  # @raise [LoginAppeared] when one of them has a login the caller didn't lock
  # @raise [User::NoTransaction] outside a transaction
  def end!(address, locked, tied_to: nil, now: Time.current)
    memberships = held { carrying(address, tied_to:) }
    logins = memberships.map(&:second)
    raise LoginAppeared unless (logins - locked.map(&:id)).empty?

    retire(memberships, now) { locked.select { logins.include?(it.id) }.each { close_login(it) } }
  end

  # Ends the login's memberships here with no person that a leaver here
  # holding the address it moved off still refuses, read under the grants
  # lock, so the move doesn't admit it here again. Run from
  # {PersonlessMemberships::Endings#run!} once the address is written; the
  # caller must already hold the login's {User::CREDENTIALS_LOCK}.
  #
  # @param login_id [String]
  # @param from [String] the old address
  # @param now [Time]
  # @return [Array<String>] the logins whose membership ended
  # @raise [User::NoTransaction] outside a transaction
  def end_refused!(login_id, from, now: Time.current)
    retire(held { self.class.refused(login_id, from).where(tenant_id: @tenant.id) }, now)
  end

  # Ties the login's memberships here with no person to the person here the
  # tenant admits who holds the address it moved off, so that person's
  # leaving refuses them, as it would have while the login carried the
  # address. A membership the grants stream links or ties already is left as
  # it is, and with no admitted holder nothing is tied, so a tie only ever
  # narrows who is admitted. Run from {PersonlessMemberships::Endings#run!}
  # once the address is written.
  #
  # @param login_id [String]
  # @param from [String] the old address
  # @return [Array<String>] the memberships the stream now ties
  # @raise [User::NoTransaction] outside a transaction
  def tie_moved!(login_id, from)
    untied = held { live.where(user_id: login_id, tied_person_id: nil) }.map(&:first)
    holder = Person.unscoped.where(tenant_id: @tenant.id).where(Person::ADMITTED).find_by("LOWER(email) = ?", from.to_s.downcase)
    return [] if untied.empty? || holder.nil?

    tied = []
    ActsAsTenant.with_tenant(@tenant) do
      AccountGrants::Repository.new.with_grants do |grants|
        tied = untied.select { grants.ties[it].nil? && grants.person_of(it).nil? }
        tied.each { grants.tie_account(tenant_user_id: it, person_id: holder.id, effective_on: @tenant.today) }
      end
    end
    tied
  end

  # Ends the login's membership here that is tied to someone forgotten or
  # gone, and this tenant's MCP access and notifications with it, so a fresh membership can
  # take its place in the same transaction. The caller must already hold
  # the login's {User::CREDENTIALS_LOCK}.
  #
  # @param account [User] locked by the caller
  # @param now [Time]
  # @return [Array<String>] the logins whose membership ended
  # @raise [User::NoTransaction] outside a transaction
  def end_tied_for_good!(account, now: Time.current)
    ended = held do
      mine = live.where(user_id: account.id)
      mine.where(Arel.sql(TenantUser::TIED_FOR_GOOD)).or(mine.where(id: gone_in_stream(mine)))
    end
    retire(ended, now) do
      account.end_mcp_access!(tenant: @tenant)
      drop_notifications_to(account)
    end
  end

  # The login's memberships, in every tenant, with no person that a leaver
  # there holding +from+ refuses: the ones {#end_refused!} ends. +unlinking+
  # counts memberships about to be unlinked as having no person already.
  #
  # @param login_id [String]
  # @param from [String] the old address
  # @param unlinking [Array<String>] ids of memberships about to lose their person
  # @return [ActiveRecord::Relation<TenantUser>]
  def self.refused(login_id, from, unlinking: [])
    live = TenantUser.unscoped.where(user_id: login_id, forgotten_at: nil)
    live.where(person_id: nil).or(live.where(id: unlinking)).where(LEAVER_AT, from)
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

  # Removes an account with no person at an admin's hand
  # ([#1031](https://github.com/espaliahq/espalia/issues/1031)). The grants
  # stream records its role and grants removed, by whom, then it ends as
  # {#end_tied_for_good!} ends one, keeping its row. Its login closes as
  # {#close_login} closes one. Takes the login's {User::CREDENTIALS_LOCK}
  # itself, before the grants.
  #
  # @param account [TenantUser]
  # @param removed_by_id [String, nil] person_id of the actor
  # @param removed_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param now [Time]
  # @return [Array<String>] the login whose membership ended
  # @raise [AccountGrants::Aggregate::AccountGone] when the account has ended, or has a person
  # @raise [AccountGrants::Aggregate::LastAdmin] when it is the last admitted admin
  def remove!(account, removed_by_id: nil, removed_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, now: Time.current)
    TenantUser.transaction do
      login = User.lock(User::CREDENTIALS_LOCK).find_by(id: account.user_id)
      raise AccountGrants::Aggregate::AccountGone, "only a live account can be removed" unless login

      ActsAsTenant.with_tenant(@tenant) { AccountGrants::CommandHandler.new.remove_account(account, removed_by_id:, removed_by_user_id:, as_platform_admin:, acting_account_id:) }
      retire(held { live.where(id: account.id, user_id: login.id) }, now) do
        close_login(login)
        drop_notifications_to(login)
      end
    end
  end

  private

  LEAVER_AT = <<~SQL.squish.freeze
    EXISTS (SELECT 1 FROM people leaver WHERE leaver.tenant_id = tenant_users.tenant_id
              AND LOWER(leaver.email) = LOWER(?) AND leaver.status = 'inactive' AND leaver.forgotten_at IS NULL)
  SQL

  def live = TenantUser.unscoped.where(tenant_id: @tenant.id, forgotten_at: nil, person_id: nil).where.not(user_id: nil)

  def tied(person_id) = live.where(tied_person_id: person_id)

  # Destroying a person writes no event, so until the next reconcile only the
  # stream still names them, by a link or a tie.
  def gone_in_stream(memberships)
    grants = ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.load_grants }
    named = memberships.pluck(:id).to_h { [ it, grants.person_of(it) || grants.ties[it] ] }.compact
    kept = Person.unscoped.where(id: named.values, forgotten_at: nil).pluck(:id)
    named.reject { |_, person_id| kept.include?(person_id) }.keys
  end

  # The fresh membership the caller links next would otherwise inherit them.
  def drop_notifications_to(account)
    Noticed::Notification.where(recipient: account)
      .where(event_id: Noticed::Event.where("params->>'tenant_id' = ?", @tenant.id).select(:id)).delete_all
  end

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
  # another tenant keeps its password, so it can sign in there on return. A
  # membership tied to someone forgotten or gone can never return.
  def member_elsewhere?(account)
    ActsAsTenant.without_tenant do
      account.tenant_users.where.not(tenant_id: @tenant.id).where.not(Arel.sql(TenantUser::TIED_FOR_GOOD)).exists?
    end
  end
end
