# frozen_string_literal: true

# Handles commands for a tenant's account grants and roles.
#
# Each command names the account and the grant or role; the date is today in
# the tenant's time zone unless the caller gives one.
#
class AccountGrants::CommandHandler
  # @param repository [AccountGrants::Repository]
  def initialize(repository: AccountGrants::Repository.new)
    @repository = repository
  end

  # @param grant [Symbol] one of {AccountGrants::Aggregate::GRANTS}
  # @param account [TenantUser]
  # @param added_by_id [String, nil] person_id of the actor
  # @param added_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param already_held [Boolean] true when recording a grant held before it was an event
  # @param effective_on [Date, nil]
  # @return [AccountGrants::Aggregate]
  def add(grant, account, added_by_id: nil, added_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, already_held: false, effective_on: nil)
    @repository.with_grants do |grants|
      settle(grants, grant, account.id, account.person_id, effective_on)
      grants.add(grant, tenant_user_id: account.id, person_id: account.person_id,
                 effective_on: effective_on || today, added_by_id:, added_by_user_id:, as_platform_admin:, acting_account_id:, already_held:)
    end
  end

  # Removes a grant from an account, or from one destroyed since it was given.
  #
  # @param grant [Symbol] one of {AccountGrants::Aggregate::GRANTS}
  # @param tenant_user_id [String]
  # @param person_id [String, nil]
  # @param removed_by_id [String, nil] person_id of the actor
  # @param removed_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param effective_on [Date, nil]
  # @return [AccountGrants::Aggregate]
  def remove(grant, tenant_user_id:, person_id:, removed_by_id: nil, removed_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, effective_on: nil)
    @repository.with_grants do |grants|
      settle(grants, grant, tenant_user_id, person_id, effective_on)
      grants.remove(grant, tenant_user_id:, person_id:, effective_on: effective_on || today, removed_by_id:,
                           removed_by_user_id:, as_platform_admin:, acting_account_id:)
    end
  end

  # Removes a grant from every account linked to a person, under one lock
  # and in one transaction, so it never clears one and fails on another. The
  # accounts are read under the lock, so a link made meanwhile is reached.
  #
  # @param grant [Symbol] one of {AccountGrants::Aggregate::GRANTS}
  # @param person_id [String]
  # @param removed_by_id [String, nil] person_id of the actor
  # @param removed_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param effective_on [Date, nil]
  # @return [AccountGrants::Aggregate]
  def remove_from_person(grant, person_id, removed_by_id: nil, removed_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, effective_on: nil)
    @repository.with_grants do |grants|
      TenantUser.where(person_id:).order(:id).each do |account|
        settle(grants, grant, account.id, person_id, effective_on)
        grants.remove(grant, tenant_user_id: account.id, person_id:, effective_on: effective_on || today, removed_by_id:,
                             removed_by_user_id:, as_platform_admin:, acting_account_id:)
      end
    end
  end

  # Sets an account's role, after recording every role the table holds that
  # the stream doesn't, so the last-admin check counts the admins there are.
  # The live accounts stay share-locked until it commits, so a forget can't
  # take an admin the check has counted.
  #
  # @param account [TenantUser]
  # @param role [String, Symbol] one of {AccountGrants::Aggregate::ROLES}
  # @param set_by_id [String, nil] person_id of the actor
  # @param set_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param effective_on [Date, nil]
  # @return [AccountGrants::Aggregate]
  # @raise [AccountGrants::Aggregate::LastAdmin] when it would demote the last admin
  # @raise [AccountGrants::Aggregate::RoleRefused] when promoting a membership tied to someone no longer admitted
  def set_role(account, role, set_by_id: nil, set_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, effective_on: nil)
    grants = @repository.with_grants do |grants|
      hold_live_accounts
      raise AccountGrants::Aggregate::RoleRefused, "a refused membership can't be promoted" if
        role.to_s != "member" && personless?(account) && tied_to_unadmitted?(grants, account)

      AccountGrants::RoleReconciliation.new(ActsAsTenant.current_tenant, repository: @repository).reconcile(grants)
      # A leaving marked in the Org Graph counts admins under this same lock,
      # so the two see each other. A sync's leaving takes no lock here, and
      # HrisSyncIssue.check_no_admin, after this and after every sync and
      # sweep, finds a tenant left with no admitted admin from its state.
      grants.set_role(tenant_user_id: account.id, person_id: account.person_id, role:,
                      effective_on: effective_on || today, set_by_id:, set_by_user_id:, as_platform_admin:, acting_account_id:,
                      admitted: TenantUser.admitted.pluck(:id))
    end
    HrisSyncIssue.check_no_admin
    grants
  end

  # Records an account with no person removed at an admin's hand: every grant
  # it holds, then its role, each naming who removed it. Counts admins as
  # {#set_role} does, so the tenant keeps an admitted admin. The caller ends
  # the row in the same transaction, while this lock is held.
  #
  # @param account [TenantUser]
  # @param removed_by_id [String, nil] person_id of the actor
  # @param removed_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @return [AccountGrants::Aggregate]
  # @raise [AccountGrants::Aggregate::AccountGone] when the account has ended, or has a person
  # @raise [AccountGrants::Aggregate::LastAdmin] when it is the last admitted admin
  def remove_account(account, removed_by_id: nil, removed_by_user_id: nil, as_platform_admin: false, acting_account_id: nil)
    @repository.with_grants do |grants|
      hold_live_accounts
      release_destroyed_links(grants, account.id, nil)
      raise AccountGrants::Aggregate::AccountGone, "only a live account with no person can be removed" unless
        live?(account) && personless?(account) && grants.person_of(account.id).nil?

      AccountGrants::RoleReconciliation.new(ActsAsTenant.current_tenant, repository: @repository).reconcile(grants)
      grants.ensure_an_admin_outlives!([ account.id ], admitted: TenantUser.admitted.pluck(:id))
      AccountGrants::Aggregate::GRANTS.each do |grant|
        settle(grants, grant, account.id, nil, nil)
        grants.remove(grant, tenant_user_id: account.id, person_id: nil, effective_on: today, removed_by_id:,
                             removed_by_user_id:, as_platform_admin:, acting_account_id:)
      end
      grants.remove_role(tenant_user_id: account.id, person_id: nil, effective_on: today, removed_by_id:,
                         removed_by_user_id:, as_platform_admin:, acting_account_id:)
    end
  end

  # Records the role of an account just inserted, in the transaction that
  # inserted it. A new member may leave an admin the only one, so the admin
  # checks run after it. In the caller's transaction they re-enter the grants
  # lock it already holds.
  #
  # @param account [TenantUser]
  # @param set_by_id [String, nil] person_id of the actor
  # @return [AccountGrants::Aggregate]
  def record_new_account(account, set_by_id: nil)
    grants = @repository.with_grants do |grants|
      grants.set_role(tenant_user_id: account.id, person_id: account.person_id, role: account.role,
                      effective_on: today, set_by_id:)
    end
    HrisSyncIssue.check_no_admin
    grants
  end

  # Links an account to its person. Links the stream records to a destroyed
  # person, or held by a destroyed account, are unlinked first: destroying
  # either writes no event.
  #
  # @param account [TenantUser]
  # @param person [Person]
  # @param match [String, Symbol] one of {AccountGrants::Aggregate::MATCHES}
  # @param linked_by_id [String, nil] person_id of the actor
  # @param linked_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @return [AccountGrants::Aggregate]
  # @raise [AccountGrants::Aggregate::LinkTaken] when the account or the person is linked elsewhere
  # @raise [AccountGrants::Aggregate::PersonForgotten] when the person was forgotten
  # @raise [AccountGrants::Aggregate::PersonLeft] when the person has left
  # @raise [AccountGrants::Aggregate::AccountGone] when the account has ended, or another login now holds it
  # @raise [AccountGrants::Aggregate::MembershipEnded] when the account is tied to someone forgotten or gone
  # @raise [AccountGrants::Aggregate::MembershipRefused] when a sign-in names an account tied to someone not admitted
  # @raise [AccountGrants::Aggregate::TieChanged] when the account was tied during the link; retrying succeeds
  # @raise [AccountGrants::Aggregate::TiedElsewhere] when a link other than an admin's names someone the account isn't tied to, while they are admitted
  # @raise [AccountGrants::Aggregate::PersonTiedElsewhere] when an admin's link names someone another account with no person is tied to
  def link_account(account, person, match:, linked_by_id: nil, linked_by_user_id: nil, as_platform_admin: false, acting_account_id: nil)
    grants = ActiveRecord::Base.transaction do
      hold_person(person.id)
      checked = end_tied_mcp_access(account)
      @repository.with_grants do |grants|
        raise AccountGrants::Aggregate::AccountGone, "an ended account can't be linked" unless live?(account)
        release_destroyed_links(grants, account.id, person.id)
        raise AccountGrants::Aggregate::MembershipEnded, "a membership tied for good can't be linked" if tied_for_good?(grants, account)
        raise AccountGrants::Aggregate::MembershipRefused, "a refused membership can't sign in to a person" if
          match.to_s == "sign_in" && tied_to_unadmitted?(grants, account)
        raise AccountGrants::Aggregate::TieChanged, "the membership was tied during the link; try again" if
          !checked && tied?(account)
        raise AccountGrants::Aggregate::PersonForgotten, "a forgotten person can't be linked" if forgotten?(person.id)
        raise AccountGrants::Aggregate::PersonLeft, "a person who has left can't be linked" if left?(person.id)

        grants.link_account(tenant_user_id: account.id, person_id: person.id, effective_on: today,
                            linked_by_id:, linked_by_user_id:, as_platform_admin:, acting_account_id:, match: match.to_s, tie_released: tied_to_unadmitted?(grants, account),
                            live: live_ties(grants, person.id),
                            **held_in_column(account, person.id, ties: match.to_s == "admin"))
      end
    end
    HrisSyncIssue.check_no_admin
    grants
  end

  # Unlinks every account linked to a person about to be forgotten, in the
  # table or the stream. A link only the table holds is recorded first, so
  # its unlink clears the column: erasure leaves no account naming them,
  # whatever wrote the link. Takes the grants lock, so the caller must hold
  # no tenant_users row yet. The accounts the table links to them are about
  # to be erased, so it refuses when they hold every admin the tenant has,
  # counted as {#set_role} counts them.
  #
  # @param person_id [String]
  # @return [Array<String>] the accounts the table linked to them, for the caller to erase
  # @raise [AccountGrants::Aggregate::LastAdmin] when erasing them would leave no admin
  def unlink_forgotten(person_id)
    linked = nil
    @repository.with_grants do |grants|
      hold_live_accounts
      AccountGrants::RoleReconciliation.new(ActsAsTenant.current_tenant, repository: @repository).reconcile(grants)
      linked = TenantUser.where(person_id:).order(:id).pluck(:id)
      tied = TenantUser.where(person_id: nil, tied_person_id: person_id).pluck(:id)
      streamed = TenantUser.where(id: grants.accounts_of(person_id), person_id: nil).pluck(:id)
      grants.ensure_an_admin_outlives!(linked | tied | streamed, admitted: admitted_before_forgetting(person_id, linked, tied))
      ids = (linked | grants.accounts_of(person_id)).sort
      linked.each do |id|
        next if grants.person_of(id) == person_id

        grants.unlink_account(tenant_user_id: id, effective_on: today, reason: :cleared)
        grants.link_account(tenant_user_id: id, person_id:, effective_on: today, already_held: true)
      end
      ids.each { grants.unlink_account(tenant_user_id: it, effective_on: today, reason: :forgotten) }
    end
    linked
  end

  # Unlinks an account from its person at an operator's hand. Its role and
  # grants stay. A link only the table holds is recorded first, as in
  # {#unlink_forgotten}, so the unlink clears the column.
  #
  # @param account [TenantUser]
  # @param check [Boolean] false when the caller runs {HrisSyncIssue.check_no_admin} once its own writes are done
  # @return [AccountGrants::Aggregate]
  def unlink_account(account, check: true)
    person_id = account.person_id
    grants = ActiveRecord::Base.transaction do
      hold_person(person_id)
      @repository.with_grants do |grants|
        release_destroyed_links(grants, account.id, person_id)
        unless grants.person_of(account.id) == person_id
          grants.unlink_account(tenant_user_id: account.id, effective_on: today, reason: :cleared)
          grants.link_account(tenant_user_id: account.id, person_id:, effective_on: today, already_held: true)
        end
        grants.unlink_account(tenant_user_id: account.id, effective_on: today, reason: :admin)
      end
    end
    HrisSyncIssue.check_no_admin if check
    grants
  end

  private

  # The caller stamps the person forgotten before unlinking, so their own
  # accounts are judged by whether they had left, as before that stamp.
  def admitted_before_forgetting(person_id, linked, tied)
    # Other people's rows aren't locked here, as {#set_role}'s read isn't;
    # HrisSyncIssue.check_no_admin catches what that lets through.
    admitted = TenantUser.admitted.pluck(:id)
    return admitted unless Person.unscoped.where(id: person_id, status: "active").exists?

    admitted | linked | TenantUser.where(id: tied).where.not(Arel.sql(TenantUser::LEAVER_ADDRESS)).pluck(:id)
  end

  # Lock order: the person's row, then the grants stream, then tenant_users
  # rows. A forget takes the person's row, then the grants lock in
  # {#unlink_forgotten}, and only then its tenant_users rows, so the two never
  # wait on each other in a cycle. A forget that committed first is re-read
  # here and drops out of the count. A link takes the person's row before
  # anything else, so it can't close a cycle with a forget. Only a release
  # older than b2 could: it held the account before waiting on the person.
  def hold_live_accounts
    TenantUser.where(tenant_id: ActsAsTenant.current_tenant.id).order(:id).lock("FOR SHARE").pluck(:id)
  end

  # The link's write to tenant_users.person_id takes this lock through the
  # foreign key. Taken before the grants lock, it waits for a forget holding
  # the row, rather than holding the grants lock the forget waits for.
  def hold_person(person_id)
    Person.unscoped.where(id: person_id).lock("FOR KEY SHARE").pick(:id)
  end

  # Read after {#release_destroyed_links}, whose unlink from a destroyed
  # person ties the account in the stream before the table hears of it.
  def tied_for_good?(grants, account)
    return true if TenantUser.uncached { TenantUser.unscoped.where(id: account.id).where(Arel.sql(TenantUser::TIED_FOR_GOOD)).exists? }

    tie = grants.ties[account.id]
    tie.present? && grants.person_of(account.id).nil? && !Person.unscoped.exists?(id: tie, forgotten_at: nil)
  end

  # Read under the grants lock, which every tie writer takes, so a tie written
  # since the caller's own check is seen.
  def tied_to_unadmitted?(grants, account)
    return true if TenantUser.uncached { TenantUser.unscoped.where(id: account.id).where(Arel.sql(TenantUser::TIED_TO_UNADMITTED)).exists? }

    tie = grants.ties[account.id]
    tie.present? && grants.person_of(account.id).nil? && !Person.unscoped.where(id: tie).where(Person::ADMITTED).exists?
  end

  # A tied membership's tokens predate its refusal, so a link that admits it
  # again ends them and its login consents afresh. The login's lock comes
  # after the person's and before the grants', as an address change takes them.
  #
  # @return [Boolean] whether the account was tied, so its tokens are ended
  def end_tied_mcp_access(account)
    login = User.find_by(id: TenantUser.unscoped.where(id: account.id).where.not(tied_person_id: nil).select(:user_id))
    login&.end_mcp_access!(tenant: account.tenant)
    login.present?
  end

  # The accounts the stream ties to the person that are still here. Removal
  # and every other ending keep the tie in the stream, so only these refuse
  # an admin's link.
  def live_ties(grants, person_id)
    tied = grants.ties.filter_map { |id, tied_to| id if tied_to == person_id }
    TenantUser.uncached { TenantUser.where(id: tied).pluck(:id) }
  end

  # Another account's link to the person, or with +ties+ its tie, that only
  # the column holds, as a release before this stream wrote them there alone.
  # No unique index on person_id stands behind this read.
  def held_in_column(account, person_id, ties:)
    others = TenantUser.unscoped.where(tenant_id: account.tenant_id, forgotten_at: nil).where.not(id: account.id)
    TenantUser.uncached do
      { linked_in_column: others.exists?(person_id:),
        tied_in_column: ties && others.exists?(person_id: nil, tied_person_id: person_id) }
    end
  end

  # Read again under the lock. A release before the stream writes a link only
  # to the column, so the stream can still show an older tie and no link.
  def personless?(account)
    TenantUser.uncached { TenantUser.unscoped.where(id: account.id, person_id: nil).exists? }
  end

  # The row, as {#end_tied_mcp_access} reads it: a tie writer's projection
  # fills it in the writer's own transaction, and a retry then sees it.
  def tied?(account)
    TenantUser.uncached { TenantUser.unscoped.where(id: account.id).where.not(tied_person_id: nil).exists? }
  end

  # A release before this stream, still serving during a deploy, writes only
  # the flag. Record what the flag says first, as reconcile would, so the
  # command acts on the grant the account holds rather than a stale stream.
  def settle(grants, grant, tenant_user_id, person_id, effective_on)
    AccountGrants::Aggregate::EVENTS.fetch(grant)
    flagged = TenantUser.where(id: tenant_user_id).pick(grant)
    return if flagged.nil? || flagged == grants.holds?(grant, tenant_user_id)

    date = effective_on || today
    if flagged
      grants.add(grant, tenant_user_id:, person_id:, effective_on: date, already_held: true)
    else
      grants.remove(grant, tenant_user_id:, person_id:, effective_on: date)
    end
  end

  def release_destroyed_links(grants, tenant_user_id, person_id)
    recorded = grants.person_of(tenant_user_id)
    if recorded && !Person.unscoped.exists?(recorded)
      grants.unlink_account(tenant_user_id:, effective_on: today, reason: :cleared)
    end

    holders = grants.accounts_of(person_id)
    (holders - TenantUser.unscoped.where(id: holders).pluck(:id)).each { grants.unlink_account(tenant_user_id: it, effective_on: today, reason: :account_removed) }
  end

  # Read again under the grants lock, as an ending commits before it is taken.
  def live?(account)
    TenantUser.uncached { TenantUser.unscoped.where(id: account.id, user_id: account.user_id, forgotten_at: nil).exists? }
  end

  def forgotten?(person_id) = Person.unscoped.where(id: person_id).where.not(forgotten_at: nil).exists?

  def left?(person_id) = Person.unscoped.where(id: person_id).where.not(status: Person::ADMITTED[:status]).exists?

  def today
    ActsAsTenant.current_tenant.today
  end
end
