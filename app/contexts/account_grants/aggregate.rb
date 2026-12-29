# frozen_string_literal: true

# Event-sourced aggregate for the grants an admin gives a member's account.
#
# One RES stream per tenant: tenant-{tenant_id}/TenantAccountGrants. It holds who
# is an Org Graph editor, who is a planner, and each account's role. Holders are keyed by account
# (tenant_user_id), not person: a destroyed account's person can come back
# with a new account, which starts without the old one's grants.
#
# Adding a grant someone holds, or removing one they don't, writes nothing,
# and so does setting a role an account already has or a link it holds. The
# tenant always keeps an admin, so demoting the last one is refused.
#
# It also records the person each account is linked to. An account links to
# one person, a person to one account, and nobody links to a person it
# unlinked as forgotten. A person forgotten with no account left no event
# here, so the command handler checks their row as well. Links held before they were events are recorded as they stand,
# even two accounts sharing a person, so an admin can decide.
#
# An account unlinked as cleared or forgotten stays tied to the person it
# stood for, so that person's leaving ends it while it has no person.
#
class AccountGrants::Aggregate
  include Shreddable::AggregateRoot

  EVENTS = {
    org_graph_editor: { added: AccountGrants::Events::OrgGraphEditorAdded, removed: AccountGrants::Events::OrgGraphEditorRemoved },
    team_planner: { added: AccountGrants::Events::PlannerAdded, removed: AccountGrants::Events::PlannerRemoved }
  }.freeze

  # The grants, named as the tenant_users columns that hold them.
  GRANTS = EVENTS.keys.freeze

  # What the addition that gave a held grant recorded: when it took effect,
  # who gave it, and whether it was held before grants were events.
  # An actor with no person here is named by their login, in added_by_user_id.
  Holding = Data.define(:person_id, :since, :added_by_id, :added_by_user_id, :as_platform_admin, :acting_account_id,
                       :already_held)

  # An account's roles, named as TenantUser's.
  ROLES = TenantUser::ROLES.values.freeze

  # Why an account was unlinked: its person was forgotten, an admin unlinked
  # it, its row was destroyed, or reconcile found the link cleared.
  UNLINK_REASONS = %w[forgotten admin account_removed cleared].freeze
  TIE_REASONS = %w[address_moved].freeze

  # The unlinks that tie the account to its person. An admin's unlink frees it.
  TIED_BY_UNLINK = %w[forgotten cleared].freeze

  # How a link's person was found.
  MATCHES = %w[sign_in hris_email provisioned admin].freeze

  # Raised when a command would leave the tenant with no admin.
  class LastAdmin < StandardError; end

  # Raised when a link is refused, for any reason below.
  class LinkRefused < StandardError; end

  # Raised when a link would break the one-account, one-person rule.
  class LinkTaken < LinkRefused; end

  # Raised when a link names a forgotten person.
  class PersonForgotten < LinkRefused; end

  # Raised when a link names a person who has left.
  class PersonLeft < LinkRefused; end

  # Raised when a link names an account that has ended, or that another login now holds.
  class AccountGone < LinkRefused; end

  # Raised when a link names a membership tied to someone forgotten or gone,
  # which never returns: giving the person a login starts a fresh one.
  class MembershipEnded < LinkRefused; end

  # Raised when a sign-in would link a membership tied to someone the tenant
  # no longer admits. Only an admin link or {Person#ensure_user!} restores it.
  class MembershipRefused < LinkRefused; end

  # Raised when a membership was tied after its link checked its tokens.
  # Retrying ends them, as the login's lock must come before the grants'.
  class TieChanged < LinkRefused; end

  # Raised when a link other than an admin's names someone other than the
  # person the membership is tied to, while that person is still here.
  class TiedElsewhere < LinkRefused; end

  # Raised when an admin's link names a person another account with no
  # person is tied to: linking them elsewhere would leave that account
  # unable to come back to the person it stood for.
  class PersonTiedElsewhere < LinkRefused; end

  # Raised when a role change names a membership tied to someone the tenant
  # no longer admits, found under the grants lock.
  class RoleRefused < StandardError; end

  def initialize
    @holdings = GRANTS.index_with { {} }
    @roles = {}
    @links = {}
    @ties = {}
    @forgotten = Set.new
  end

  # @return [Hash{String => String}] each account's id to its role
  def roles
    @roles.transform_values(&:first)
  end

  # @return [Hash{String => String, nil}] each account with a role to its person's id when the role was set
  def role_holders
    @roles.transform_values(&:last)
  end

  # @param tenant_user_id [String]
  # @return [String, nil] the account's role, nil when none is recorded
  def role_of(tenant_user_id)
    @roles[tenant_user_id.to_s]&.first
  end

  # @return [Hash{String => String}] each linked account's id to its person's id
  def links
    @links.dup
  end

  # @param tenant_user_id [String]
  # @return [String, nil] the person the account is linked to
  def person_of(tenant_user_id)
    @links[tenant_user_id.to_s]
  end

  # @return [Hash{String => String}] each account tied to a person, to that person's id
  def ties
    @ties.dup
  end

  # @param person_id [String]
  # @return [Array<String>] the accounts linked to the person; more than one only for links recorded as held
  def accounts_of(person_id)
    @links.filter_map { |id, linked| id if linked == person_id.to_s }
  end

  # Only admins the tenant still admits count: one who has left can't use the role.
  #
  # @param tenant_user_ids [Array<String>] the accounts about to stop signing in
  # @param admitted [Array<String>] the tenant's admitted accounts ({TenantUser.admitted})
  # @raise [LastAdmin] when the tenant has an admitted admin and every one is among them
  def ensure_an_admin_outlives!(tenant_user_ids, admitted:)
    admins = admitted_admins(admitted)
    raise LastAdmin, "the organisation must keep an admin" if admins.any? && (admins - tenant_user_ids.map(&:to_s)).empty?
  end

  # @return [Hash{String => Array<String>}] each person linked to more than one account, to those accounts
  def shared_people
    @links.group_by(&:last).filter_map { |person, pairs| [ person, pairs.map(&:first) ] if pairs.size > 1 }.to_h
  end

  # @param grant [Symbol] one of {GRANTS}
  # @param tenant_user_id [String]
  # @return [Boolean]
  def holds?(grant, tenant_user_id)
    holdings(grant).key?(tenant_user_id.to_s)
  end

  # @param grant [Symbol] one of {GRANTS}
  # @return [Hash{String => String, nil}] each holding account's id to its person's id
  def holders(grant)
    holdings(grant).transform_values(&:person_id)
  end

  # @param grant [Symbol] one of {GRANTS}
  # @return [Hash{String => Holding}] each holding account's id to how it came to hold the grant
  def holdings(grant)
    @holdings.fetch(grant)
  end

  # @param grant [Symbol] one of {GRANTS}
  # @param tenant_user_id [String]
  # @param person_id [String, nil]
  # @param effective_on [Date, String]
  # @param added_by_id [String, nil] person_id of the actor
  # @param added_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param already_held [Boolean] true when recording a grant held before it was an event
  # @raise [KeyError] for an unknown grant
  def add(grant, tenant_user_id:, person_id:, effective_on:, added_by_id: nil, added_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, already_held: false)
    added = EVENTS.fetch(grant).fetch(:added)
    return if holds?(grant, tenant_user_id)

    apply(added.new(data: {
      tenant_user_id: tenant_user_id.to_s, person_id: person_id, effective_on: effective_on.to_date.iso8601,
      added_by_id: added_by_id, already_held: already_held, **by_user(:added, added_by_id, added_by_user_id, as_platform_admin, acting_account_id)
    }))
  end

  # @param grant [Symbol] one of {GRANTS}
  # @param tenant_user_id [String]
  # @param person_id [String, nil]
  # @param effective_on [Date, String]
  # @param removed_by_id [String, nil] person_id of the actor
  # @param removed_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @raise [KeyError] for an unknown grant
  def remove(grant, tenant_user_id:, person_id:, effective_on:, removed_by_id: nil, removed_by_user_id: nil, as_platform_admin: false, acting_account_id: nil)
    removed = EVENTS.fetch(grant).fetch(:removed)
    return unless holds?(grant, tenant_user_id)

    apply(removed.new(data: {
      tenant_user_id: tenant_user_id.to_s, person_id: person_id, effective_on: effective_on.to_date.iso8601,
      removed_by_id: removed_by_id, **by_user(:removed, removed_by_id, removed_by_user_id, as_platform_admin, acting_account_id)
    }))
  end

  # Recording a role held before roles were events skips the last-admin
  # check, since the table it comes from is the truth.
  #
  # @param tenant_user_id [String]
  # @param person_id [String, nil]
  # @param role [String, Symbol] one of {ROLES}
  # @param effective_on [Date, String]
  # @param set_by_id [String, nil] person_id of the actor
  # @param set_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param already_held [Boolean] true when recording a role held before it was an event
  # @param admitted [Array<String>, nil] the tenant's admitted accounts, so only they count as
  #   admins; nil where no admin can be demoted, as for an account just inserted
  # @raise [ArgumentError] for an unknown role
  # @raise [LastAdmin] when it would demote the tenant's last admitted admin
  def set_role(tenant_user_id:, person_id:, role:, effective_on:, set_by_id: nil, set_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, already_held: false,
               admitted: nil)
    role = role.to_s
    raise ArgumentError, "unknown role: #{role}" unless ROLES.include?(role)

    id = tenant_user_id.to_s
    return if role_of(id) == role
    raise LastAdmin, "the organisation must keep an admin" if !already_held && last_admin?(id, admitted)

    apply(AccountGrants::Events::AccountRoleSet.new(data: {
      tenant_user_id: id, person_id: person_id, role: role, effective_on: effective_on.to_date.iso8601,
      set_by_id: set_by_id, already_held: already_held, **by_user(:set, set_by_id, set_by_user_id, as_platform_admin, acting_account_id)
    }))
  end

  # @param tenant_user_id [String] an account destroyed or forgotten since its role was set
  # @param person_id [String, nil]
  # @param effective_on [Date, String]
  # @param removed_by_id [String, nil] person_id of the actor, nil when reconcile records it
  # @param removed_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  def remove_role(tenant_user_id:, person_id:, effective_on:, removed_by_id: nil, removed_by_user_id: nil, as_platform_admin: false, acting_account_id: nil)
    id = tenant_user_id.to_s
    return unless @roles.key?(id)

    apply(AccountGrants::Events::AccountRoleRemoved.new(data: {
      tenant_user_id: id, person_id: person_id, effective_on: effective_on.to_date.iso8601,
      removed_by_id: removed_by_id, **by_user(:removed, removed_by_id, removed_by_user_id, as_platform_admin, acting_account_id)
    }))
  end

  # Recording a link held before links were events skips the rules, since the
  # table it comes from is the truth.
  #
  # @param tenant_user_id [String]
  # @param person_id [String]
  # @param effective_on [Date, String]
  # @param linked_by_id [String, nil] person_id of the actor
  # @param linked_by_user_id [String, nil] user_id of an actor with no person here
  # @param as_platform_admin [Boolean] true when that actor had no membership here
  # @param acting_account_id [String, nil] the membership that actor acted through, when they had one
  # @param match [String, nil] one of {MATCHES}, nil when recorded as held
  # @param already_held [Boolean] true when recording a link made before links were events
  # @param tie_released [Boolean] true when the person the account is tied to is no longer admitted
  # @param linked_in_column [Boolean] true when only the column links the person to another account
  # @param tied_in_column [Boolean] true when only the column ties another account with no person to them
  # @param live [Array<String>, nil] the accounts still here; a tie held by any other has ended with its account
  # @raise [ArgumentError] for an unknown match
  # @raise [LinkTaken] when the account or the person is linked elsewhere
  # @raise [PersonForgotten] when the person was forgotten
  # @raise [TiedElsewhere] when a link other than an admin's names someone the account isn't tied to
  # @raise [PersonTiedElsewhere] when an admin's link names someone another account with no person is tied to
  def link_account(tenant_user_id:, person_id:, effective_on:, linked_by_id: nil, linked_by_user_id: nil, as_platform_admin: false, acting_account_id: nil, match: nil,
                   already_held: false, tie_released: false, linked_in_column: false, tied_in_column: false, live: nil)
    raise ArgumentError, "unknown match: #{match}" unless match.nil? || MATCHES.include?(match.to_s)

    id = tenant_user_id.to_s
    person_id = person_id.to_s
    return if person_of(id) == person_id

    unless already_held
      raise PersonForgotten, "a forgotten person can't be linked" if @forgotten.include?(person_id)
      raise LinkTaken, "the account is linked to another person" if person_of(id)
      raise LinkTaken, "the person is linked to another account" if accounts_of(person_id).any? || linked_in_column
      raise TiedElsewhere, "the account is tied to another person" if
        !tie_released && match.to_s != "admin" && @ties.key?(id) && @ties[id] != person_id
      raise PersonTiedElsewhere, "another account is tied to the person" if
        match.to_s == "admin" && (tied_in_column || tied_by_another?(id, person_id, live))
    end

    apply(AccountGrants::Events::AccountLinkedToPerson.new(data: {
      tenant_user_id: id, person_id: person_id, effective_on: effective_on.to_date.iso8601,
      linked_by_id: linked_by_id, match: match&.to_s, already_held: already_held,
      **by_user(:linked, linked_by_id, linked_by_user_id, as_platform_admin, acting_account_id)
    }))
  end

  # @param tenant_user_id [String]
  # @param effective_on [Date, String]
  # @param reason [String, Symbol] one of {UNLINK_REASONS}
  # @param unlinked_by_id [String, nil] person_id of the actor, nil when none
  # @raise [ArgumentError] for an unknown reason
  def unlink_account(tenant_user_id:, effective_on:, reason:, unlinked_by_id: nil)
    reason = reason.to_s
    raise ArgumentError, "unknown reason: #{reason}" unless UNLINK_REASONS.include?(reason)

    id = tenant_user_id.to_s
    person_id = person_of(id)
    return unless person_id

    apply(AccountGrants::Events::AccountUnlinkedFromPerson.new(data: {
      tenant_user_id: id, person_id: person_id, effective_on: effective_on.to_date.iso8601,
      unlinked_by_id: unlinked_by_id, reason: reason
    }))
  end

  # Ties an account with no person to the person who held its login's
  # address. A tie already held stays: replacing one could admit again a
  # membership refused for it.
  #
  # @param tenant_user_id [String]
  # @param person_id [String]
  # @param effective_on [Date, String]
  # @param reason [String] one of {TIE_REASONS}
  # @raise [ArgumentError] for an unknown reason
  def tie_account(tenant_user_id:, person_id:, effective_on:, reason: "address_moved")
    raise ArgumentError, "unknown reason: #{reason}" unless TIE_REASONS.include?(reason.to_s)

    id = tenant_user_id.to_s
    return if person_of(id) || @ties.key?(id)

    apply(AccountGrants::Events::AccountTiedToPerson.new(data: {
      tenant_user_id: id, person_id: person_id.to_s, effective_on: effective_on.to_date.iso8601, reason: reason.to_s
    }))
  end

  on(AccountGrants::Events::AccountRoleSet) do |event|
    @roles[event.data[:tenant_user_id]] = event.data.values_at(:role, :person_id)
  end
  on(AccountGrants::Events::AccountRoleRemoved) { |event| @roles.delete(event.data[:tenant_user_id]) }

  EVENTS.each do |grant, events|
    on(events.fetch(:added)) do |event|
      data = event.data
      @holdings[grant][data[:tenant_user_id]] = Holding.new(
        person_id: data[:person_id], since: Date.iso8601(data[:effective_on]),
        added_by_id: data[:added_by_id], added_by_user_id: data[:added_by_user_id],
        as_platform_admin: data[:as_platform_admin] == true, acting_account_id: data[:acting_account_id],
        already_held: data[:already_held] == true
      )
    end
    on(events.fetch(:removed)) { |event| @holdings[grant].delete(event.data[:tenant_user_id]) }
  end

  on(AccountGrants::Events::AccountLinkedToPerson) do |event|
    @links[event.data[:tenant_user_id]] = event.data[:person_id]
  end
  on(AccountGrants::Events::AccountUnlinkedFromPerson) do |event|
    id, person_id, reason = event.data.values_at(:tenant_user_id, :person_id, :reason)
    @links.delete(id)
    @forgotten << person_id if reason == "forgotten"
    if TIED_BY_UNLINK.include?(reason)
      @ties[id] = person_id
    else
      @ties.delete(id)
    end
  end
  on(AccountGrants::Events::AccountTiedToPerson) do |event|
    @ties[event.data[:tenant_user_id]] = event.data[:person_id]
  end

  private

  # An actor with no person here is named by their login, as PersonLeft's marked_by_user_id does. One with
  # no membership is marked as a platform admin then, as HrisLeavingsConfirmation marks one; one with a
  # membership names it too, so a login that comes back later as someone else isn't taken for them.
  def by_user(verb, person_id, user_id, as_platform_admin, acting_account_id)
    return {} if person_id || user_id.nil?

    acting = as_platform_admin ? { as_platform_admin: true } : { acting_account_id: acting_account_id&.to_s }.compact
    { "#{verb}_by_user_id": user_id.to_s, **acting }
  end

  def tied_by_another?(tenant_user_id, person_id, live)
    @ties.any? do |other, tied|
      other != tenant_user_id && tied == person_id && person_of(other).nil? && (live.nil? || live.include?(other))
    end
  end

  def last_admin?(tenant_user_id, admitted)
    admins = admitted ? admitted_admins(admitted) : roles.filter_map { |id, role| id if role == "admin" }
    admins == [ tenant_user_id ]
  end

  def admitted_admins(admitted)
    admitted = admitted.map(&:to_s)
    roles.filter_map { |id, role| id if role == "admin" && admitted.include?(id) }
  end
end
