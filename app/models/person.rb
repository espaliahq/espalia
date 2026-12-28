# frozen_string_literal: true

# An organisational entity representing a person in the org chart.
#
# A Person may be created by HRIS sync or manually. They are linked to a User
# (via TenantUser) for authentication, but many Persons won't have a corresponding
# User (e.g. HRIS-imported people who haven't logged in yet).
#
# @example
#   person = Person.new(email: "alice@example.com", tenant: tenant)
#   person.name = "Alice Smith"
#
class Person < ApplicationRecord
  acts_as_tenant :tenant

  # A person's level is their Org Graph level fact. The old column is ignored
  # before it is dropped, so no running server still selects it when it goes.
  self.ignored_columns += [ "hris_level_ordinal" ]

  include HasTypeId
  has_typeid :per
  include LoginFollowsAddress

  belongs_to :tenant
  belongs_to :manager, class_name: "Person", optional: true
  has_many :direct_reports, class_name: "Person", foreign_key: :manager_id, dependent: :nullify, inverse_of: :manager
  has_one :tenant_user, dependent: :nullify
  has_one :user, through: :tenant_user

  # Who a tenant still admits: not left, not forgotten. TenantUser.admitted
  # reads the same columns, so the two never disagree.
  ADMITTED = { status: "active", forgotten_at: nil }.freeze

  scope :active, -> { where(status: "active") }
  scope :admitted, -> { where(ADMITTED) }
  scope :inactive, -> { where(status: "inactive") }
  scope :hris_managed, -> { where.not(hris_source: nil) }
  scope :forgotten, -> { where.not(forgotten_at: nil) }
  scope :remembered, -> { where(forgotten_at: nil) }
  scope :in_no_unit, -> { where.not(id: OrgMembership.in_live_units.select(:person_id)) }

  # Whom an admin may link an account with no person to: someone admitted
  # here with no account, whom no other account with no person is tied to.
  # {Operations::Tenants::LinkAccount} refuses the rest itself.
  #
  # @param account [TenantUser]
  # @return [ActiveRecord::Relation<Person>]
  def self.linkable_to(account)
    accounts = TenantUser.unscoped.where(tenant_id: account.tenant_id, forgotten_at: nil)
    admitted.where.not(id: accounts.where.not(person_id: nil).select(:person_id))
      .where.not(id: accounts.where(person_id: nil).where.not(id: account.id).where.not(tied_person_id: nil).select(:tied_person_id))
  end

  # The one way to find a Person from an identity another system holds: the
  # HRIS id when the caller has one from the source this tenant syncs from,
  # else the email, compared lower-cased. Scoped by acts_as_tenant.
  #
  # @param email [String, nil]
  # @param external_id [String, nil] an id from `hris_source`
  # @param hris_source [String, nil] the system `external_id` comes from
  # @return [Person, nil]
  def self.identified_by(email:, external_id: nil, hris_source: nil)
    if external_id.present? && hris_source.present?
      person = find_by(hris_source: hris_source, external_id: external_id.to_s)
      return person if person
    end
    return nil if email.blank?

    find_by("LOWER(email) = ?", email.to_s.strip.downcase)
  end

  normalizes :email, with: ->(email) { email.strip.downcase }
  validates :email, presence: true, format: { with: URI::MailTo::EMAIL_REGEXP }, unless: :forgotten?
  validates :name, presence: true

  # The name {OrgGraph::Forgetting} stores in place of an erased one. A check
  # constraint holds every forgotten row to it, so a pluck reads it too.
  FORMER_MEMBER = "Former member"

  USER_EMAIL_INDEX = "index_users_on_email"

  # The stand-in stays whole, so a greeting never reads "Former".
  #
  # @param name [String, nil]
  # @return [String, nil]
  def self.first_name(name)
    name == FORMER_MEMBER ? name : name.to_s.split.first.presence
  end

  # @return [Boolean] whether {OrgGraph::Forgetting} erased this person's identifiers
  def forgotten? = forgotten_at.present?

  # @return [Boolean] whether this person is one {ADMITTED} holds: still here and not forgotten
  def admitted? = ADMITTED.all? { |attribute, value| self[attribute] == value }

  validates :status, inclusion: { in: %w[active inactive] }

  # Inside the save's transaction, so no crash can leave a leaver's token live.
  after_save -> { end_mcp_access_of_logins!(@logins_locked_on_save) }, if: :admission_changed?

  # Ends the MCP access in this tenant of each login this person reaches:
  # their own, and any with no person that carries their address. Runs both
  # when they stop being admitted and when they are admitted again, so a token
  # that outlived a leaving never returns with them. Ends only live tokens,
  # grants and approvals, so a second call writes nothing.
  #
  # When the same save changed the address, the logins were locked in one
  # batch already, so a login found here outside it raises rather than being
  # locked out of order.
  #
  # @param locked [Array<String>, nil] the logins the save locked in one batch
  # @return [void]
  # @raise [User::NoTransaction] outside a transaction
  # @raise [PersonlessMemberships::LoginAppeared] when a login outside that batch is found
  def end_mcp_access_of_logins!(locked = nil)
    ids = TenantUser.uncached { reached_logins.pluck(:user_id) }
    raise PersonlessMemberships::LoginAppeared if locked && (ids - locked).any?

    User.where(id: ids).order(:id).each { it.end_mcp_access!(tenant:) }
  end

  # Whether marking this person as left would leave the tenant with no admin:
  # every admin login {HrisSyncIssue.check_no_admin} counts as admitted is one
  # their leaving takes out of admission, the person-less ones carrying their
  # address included.
  #
  # @return [Boolean]
  def leaving_ends_every_admin?
    TenantUser.uncached do
      TenantUser.admitted_admins.exists?(user_id: reached_logins) && !TenantUser.admitted_admins(leaving: reached_logins).exists?
    end
  end

  # Whether any login their leaving would end holds this tenant's admin role,
  # admitted or not, so a returning admin counts too.
  #
  # @return [Boolean]
  def reaches_admin? = TenantUser.uncached { TenantUser.where(role: :admin).exists?(user_id: reached_logins) }

  # @param user [User, nil]
  # @return [Boolean] whether this person's leaving would end that login's access here
  def reaches_login?(user) = user.present? && TenantUser.uncached { reached_logins.where(user_id: user.id).exists? }

  # The User used to deliver a notification directed at this person, lazily
  # provisioning one (with the linking TenantUser) when none exists yet — so a
  # notification reaches an HRIS-imported person who has never logged in. A
  # person who has left gets none, whether or not they have an account. The
  # account starts with a random password; the person claims it later via
  # password reset or Google SSO (both match on email), and an existing-but-
  # unlinked membership is adopted rather than duplicated. An existing account
  # with no membership gets fresh credentials ({User#replace_credentials!})
  # before it is linked. Idempotent and safe under concurrent provisioning.
  #
  # @return [User, nil] nil for a person who has left or been forgotten; when
  #   another person here holds the linked account's address; and when the
  #   account for this person's address is another person's here or its
  #   address is disputed ({User#address_disputed?})
  # @raise [ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique] when a save
  #   fails. Inside a caller's transaction it raises at once. Outside one, for an
  #   address another provision took it looks once more; after any other
  #   collision it returns the account a concurrent provision linked, or nil for
  #   a person who left or was forgotten meanwhile, and raises only when neither holds.
  def ensure_user!
    return nil unless admitted?

    # The caller's copy may predate a leave, a forgetting or a relink, so one
    # query reads again that this account's membership here still links to
    # this person, and that they are admitted. The tenant may not be set here,
    # so it drops the default scopes and states their conditions itself.
    # Someone who leaves after this read and before delivery is still told:
    # only a lock held until delivery would close that, and it isn't worth one.
    existing = user
    if existing
      return unless still_linked?(existing)
      return (existing unless existing.address_held_by_another?(tenant:))
    end

    ActsAsTenant.with_tenant(tenant) do
      User.transaction do
        # Forgetting locks this row too, so the email read here is never one
        # it has just erased.
        lock!
        next unless admitted?

        address = email.to_s.downcase
        found = User.lock_by_email(address)
        next if found&.address_disputed?

        account = found&.tap { it.replace_credentials! if it.unvouched? } ||
                  User.create!(email: address, password: SecureRandom.hex(24))
        PersonlessMemberships.new(tenant).end_tied_for_good!(account) if found
        membership = TenantUser.find_or_initialize_by(tenant: tenant, user: account)
        next if membership.person_id.present? && membership.person_id != id
        next if membership.person_id.nil? && tied_elsewhere?(membership)

        membership.role ||= :member
        membership.save!
        membership.link_to!(self, match: :provisioned) if membership.person_id.nil?
        AccountGrants::CommandHandler.new.record_new_account(membership) if membership.previously_new_record?
        account
      end
    end
  rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => error
    # Another person's provision created the account for this address after the
    # lookup; looking again finds it. Inside a caller's transaction the failed
    # insert may have aborted it, so only the caller can start again.
    attempts = (attempts || 0) + 1
    in_callers_transaction = User.connection.transaction_open?
    retry if attempts == 1 && address_taken?(error) && !in_callers_transaction
    raise if error.is_a?(ActiveRecord::RecordInvalid) || address_taken?(error) || in_callers_transaction

    # A concurrent provision won the race; re-resolve the now-linked user.
    reload
    return nil unless admitted?

    linked = user || raise
    linked unless linked.address_held_by_another?(tenant:)
  end

  REPORT_TREE_SQL = <<~SQL.squish
    WITH RECURSIVE report_tree AS (
      SELECT id FROM people
      WHERE manager_id = :root_id AND tenant_id = :tenant_id
      UNION
      SELECT p.id FROM people p
      INNER JOIN report_tree rt ON p.manager_id = rt.id
      WHERE p.tenant_id = :tenant_id
    )
    SELECT id FROM report_tree WHERE id != :root_id
  SQL
  private_constant :REPORT_TREE_SQL

  # The transitive closure of `manager_id` upward — direct manager,
  # skip-level, skip-skip, etc. Used by {EvidencePolicy} to gate
  # access to anyone in the hierarchy above the assessee.
  #
  # Detects cycles defensively: if the graph contains a loop (data bug)
  # the walk stops at the first repeated person rather than spinning.
  #
  # @return [Array<Person>] managers ordered closest-first; empty when
  #   the person has no manager set
  def manager_chain
    chain = []
    seen = Set.new([ id ])
    current = manager
    while current && !seen.include?(current.id)
      chain << current
      seen << current.id
      current = current.manager
    end
    chain
  end

  # Whether the given person is anywhere in this person's manager
  # hierarchy (direct manager, skip-level, etc.).
  #
  # @param other [Person, nil]
  # @return [Boolean]
  def managed_by?(other)
    return false if other.nil?

    manager_chain.any? { |m| m.id == other.id }
  end

  # All people anywhere below this person in the org chart — direct reports,
  # their reports, and so on — resolved in a single recursive query and scoped
  # to this person's tenant. Returned as a relation for composability
  # (e.g. chaining further `where`s).
  #
  # Cycle-safe: the recursive `UNION` stops re-adding already-seen ids, and the
  # result excludes the person themselves — a defensive guard against a manager
  # loop that points back at the root (mirrors {#manager_chain}'s guard).
  #
  # @return [ActiveRecord::Relation<Person>] descendants; never includes self
  def all_reports
    ids = self.class.connection.select_values(
      self.class.sanitize_sql_array([ REPORT_TREE_SQL, { root_id: id, tenant_id: tenant_id } ])
    )
    self.class.where(id: ids)
  end

  # Everyone below this person in the line whom a manager can still see:
  # direct reports, their reports, and so on. The walk runs through a manager
  # who has left or was forgotten, so the people under them stay in the line.
  # Someone who has left, or was forgotten, sees no one.
  #
  # @return [ActiveRecord::Relation<Person>] remembered people below; empty
  #   unless this person is active and remembered
  def line_below
    return self.class.none unless status == "active" && !forgotten?

    self.class.where("people.id IN (#{REPORT_TREE_SQL})", root_id: id, tenant_id: tenant_id).remembered
  end

  # Whether anyone in this person's org subtree has reports of their own —
  # the "manager of managers" shape that qualifies someone to facilitate
  # calibration sessions. all_reports is transitive, so any person managed
  # by a subtree member implies subtree depth ≥ 2. The single source for
  # this predicate — CalibrationSessionPolicy and the nav link both read it.
  #
  # @return [Boolean]
  def manages_managers?
    self.class.where(manager_id: all_reports.select(:id)).exists?
  end

  private

  # A leaver created as one, or whose address moves onto a stray login, takes
  # that login out of admission too.
  def admission_changed?
    return true if saved_change_to_email? && !admitted?
    return false unless saved_change_to_status? || saved_change_to_forgotten_at?

    admitted? != (status_before_last_save == "active" && forgotten_at_before_last_save.nil?)
  end

  # The logins with no person that {#end_mcp_access_of_logins!} goes on to
  # lock, so LoginFollowsAddress locks them in its one batch.
  def logins_reached_on_save
    return [] unless admission_changed?

    reached_logins.where(person_id: nil).pluck(:user_id)
  end

  # `unscoped`, since the HRIS sync and the Org Graph call this with whatever
  # tenant is current.
  def reached_logins
    memberships = TenantUser.unscoped.where(tenant_id:, forgotten_at: nil).where.not(user_id: nil)
    reached = memberships.where(person_id: id).or(memberships.where(person_id: nil, tied_person_id: id))
    return reached.select(:user_id) if email.blank?

    reached.or(memberships.where(person_id: nil, user_id: User.where("LOWER(email) = ?", email.downcase).select(:id)))
           .select(:user_id)
  end

  # A membership tied to someone still here waits for them; the grants stream
  # would refuse this link anyway, and delivery should pass it over quietly.
  def tied_elsewhere?(membership)
    tie = membership.tied_person_id
    tie.present? && tie != id && Person.unscoped.where(tenant_id:, id: tie).where(ADMITTED).exists?
  end

  # `unscoped` drops TenantUser's tenant and forgotten conditions and Person's
  # tenant condition; the tenant and "not forgotten" are restated here.
  def still_linked?(account)
    TenantUser.unscoped.where(tenant_id:, person_id: id, user_id: account.id, forgotten_at: nil)
      .exists?(person_id: Person.unscoped.admitted.where(tenant_id:, id:).select(:id))
  end

  # Only the account's own address taken: by Devise's uniqueness validation, or
  # by the unique index when the other account committed after that check.
  def address_taken?(error)
    case error
    when ActiveRecord::RecordInvalid
      account = error.record
      account.is_a?(User) && account.errors.details == { email: [ { error: :taken, value: account.email } ] }
    when ActiveRecord::RecordNotUnique
      error.cause.respond_to?(:result) && error.cause.result&.error_field(PG::PG_DIAG_CONSTRAINT_NAME) == USER_EMAIL_INDEX
    end
  end
end
