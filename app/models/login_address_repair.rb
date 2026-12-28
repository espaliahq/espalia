# frozen_string_literal: true

# Settles, for an operator, logins whose address no longer matches a person
# they are linked to. {LoginFollowsAddress} settles each change as it lands;
# this settles what it couldn't, and what came before it.
#
# Each login is taken under its people's rows, then its own, as the follow
# takes them:
# - +followed+: every person it is linked to holds one address that no other
#   login has, so it moves there with fresh credentials.
# - +unlinked+: otherwise, while a person it is linked to still holds its
#   address, each link to a person holding another address is undone, and
#   the login's MCP access in that tenant ends. Roles and grants stay.
# - +cleared+: as +unlinked+, when no person it is linked to holds its
#   address any more, so it is cleared as a forget clears one: nothing finds
#   it by that address again.
# - +last_admin+: clearing it would leave a tenant with no admin able to
#   sign in. Nothing changes.
# - +still_linked+: another person holds its address while it is still
#   linked to someone who holds it too. Nothing changes; an operator decides.
#
# An unlinked or cleared login keeps its roles and grants on a membership
# with no person, so each result counts what that leaves behind, for an
# operator to grant again deliberately. A followed or cleared login's
# membership with no person ends where a leaver holding its old address
# refuses it, and each result counts the grants those memberships held. A login that fails is reported by id
# and its error's class, and the rest are still settled.
#
# Dry by default. Reports ids and counts only, never an address.
class LoginAddressRepair
  REFUSED = %i[last_admin still_linked failed].freeze

  # +stranded+ counts the memberships left holding each grant with no person;
  # +ending+ counts the ones that end holding it; +error+ is the class of what
  # a +failed+ login raised. Both counts are read before anything changes.
  Result = Data.define(:user_id, :outcome, :stranded, :ending, :error) do
    def initialize(user_id:, outcome:, stranded: {}, ending: {}, error: nil) = super
  end

  GRANTS = { admin: :admin?, org_graph_editor: :org_graph_editor?, team_planner: :team_planner? }.freeze

  # @return [Array<String>] ids of logins linked to a person holding another address
  def self.disputed_ids
    ActsAsTenant.without_tenant do
      TenantUser.joins(:person, :user).where(people: { forgotten_at: nil })
        .where("lower(people.email) IS DISTINCT FROM users.email").distinct.order(:user_id).pluck(:user_id)
    end
  end

  # @param write [Boolean] false reports what it would do and changes nothing
  def initialize(write: false)
    @write = write
  end

  # @param user_ids [Array<String>]
  # @return [Array<Result>]
  def call(user_ids = self.class.disputed_ids)
    user_ids.filter_map { settle(it) }
  end

  private

  def settle(user_id)
    result = ActsAsTenant.without_tenant { User.transaction { decide_and_apply(user_id) } }
    ApplicationCable::Connection.disconnect([ user_id ]) if @write && result && REFUSED.exclude?(result.outcome)
    result
  rescue StandardError => e
    Result.new(user_id:, outcome: :failed, error: e.class.name)
  end

  def decide_and_apply(user_id)
    Person.unscoped.lock.where(id: TenantUser.where(user_id:).select(:person_id)).order(:id).pluck(:id)
    login = User.lock(User::CREDENTIALS_LOCK).find_by(id: user_id)
    return unless login

    live = TenantUser.where(user_id:).joins(:person).where(people: { forgotten_at: nil }).includes(:person, :tenant).order(:id).to_a
    differing, agreeing = live.partition { it.person.email.to_s.downcase != login.email }
    return if differing.empty?

    outcome = outcome_for(login, differing, agreeing)
    ends = ending(login, outcome, differing)
    result = Result.new(user_id:, outcome:, stranded: count_grants(stranded(outcome, differing) - ends), ending: count_grants(ends))
    apply(login, outcome, differing) if @write && REFUSED.exclude?(outcome)
    result
  end

  # A clear leaves every membership of the login unusable, not only the ones it unlinks.
  def stranded(outcome, differing)
    case outcome
    when :unlinked then differing
    when :cleared then TenantUser.where(user_id: differing.first.user_id).to_a
    else []
    end
  end

  # The memberships the address change ends, by the rule the ending applies.
  def ending(login, outcome, differing)
    return [] unless %i[followed cleared].include?(outcome)

    unlinking = outcome == :cleared ? differing.map(&:id) : []
    PersonlessMemberships.refused(login.id, login.email, unlinking:).to_a
  end

  def count_grants(memberships)
    GRANTS.transform_values { |grant| memberships.count(&grant) }.select { |_, count| count.positive? }
  end

  def outcome_for(login, differing, agreeing)
    addresses = differing.map { it.person.email.downcase }.uniq
    return :followed if agreeing.empty? && addresses.one? && !User.where(email: addresses.first).exists?

    if agreeing.any?
      return held_by_another?(login, linked: differing + agreeing) ? :still_linked : :unlinked
    end

    leaves_no_admin?(login) ? :last_admin : :cleared
  end

  # A followed or cleared login has its address written before any grants
  # lock. An unlink or a clear then takes every grants lock in one
  # tenant-id-ordered pass: the unlinks', and for a clear the endings' too.
  # Each tenant is checked for its admins last in its turn, as a check
  # between an unlink and its membership's ending reads a state that never
  # commits.
  def apply(login, outcome, differing)
    if outcome == :followed
      login.replace_credentials!(email: differing.first.person.email.downcase)
    else
      endings = PersonlessMemberships::Endings.new
      differing.each do |link|
        endings.add(link.tenant) do
          ActsAsTenant.with_tenant(link.tenant) { AccountGrants::CommandHandler.new.unlink_account(link, check: false) }
          login.end_mcp_access!(tenant: link.tenant)
        end
      end
      # After the unlinks, so each tenant's ending sees the membership they leave with no person.
      login.clear_identity!(endings:) if outcome == :cleared
      differing.map(&:tenant).uniq.each { |tenant| endings.add(tenant) { ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.check_no_admin } } }
      endings.run!
    end
    HrisSyncIssue.remove_login_rows(user_id: login.id)
  end

  def held_by_another?(login, linked:)
    Person.unscoped.where(forgotten_at: nil).where("lower(email) = ?", login.email).where.not(id: linked.map(&:person_id)).exists?
  end

  # Would clearing this login leave a tenant with no admin who can act? Every
  # admin membership of the login counts, since a clear leaves its role behind
  # with no person; the other admins count only when admitted.
  def leaves_no_admin?(login)
    TenantUser.where(user_id: login.id, role: :admin).pluck(:tenant_id).any? do |tenant_id|
      TenantUser.admitted_admins.where(tenant_id:).where.not(user_id: login.id).includes(:user)
        .none? { usable?(it.user) }
    end
  end

  def usable?(user)
    !user.email.end_with?("@#{User::CLEARED_EMAIL_DOMAIN}") && !user.address_disputed?
  end
end
