# frozen_string_literal: true

# Authentication identity for an Espalia user.
#
# User holds global Devise credentials. It is NOT tenant-scoped — the same
# User can belong to multiple tenants via TenantUser join records. Tenant
# context (role, linked Person) lives on TenantUser, not here.
#
# @example
#   user = User.new(email: "alice@example.com", password: "s3cr3t")
#
class User < ApplicationRecord
  include HasTypeId
  has_typeid :usr

  has_many :tenant_users, dependent: :destroy
  has_many :admitted_tenant_users, -> { admitted }, class_name: "TenantUser", inverse_of: :user
  # The tenants this login may act in. Every access check reads this.
  has_many :tenants, through: :admitted_tenant_users
  # Every live membership, the left ones too. Only for decisions about the
  # login itself, such as whether forgetting may clear it; never for access.
  has_many :tenants_including_left, through: :tenant_users, source: :tenant

  # In-app notifications addressed to this user (Noticed). The record is the
  # cross-channel anchor: it always exists and its read state drives the
  # smart-escalation gate, even when the user has the in-app channel disabled
  # (in which case it simply doesn't surface in the inbox).
  has_many :notifications, as: :recipient, class_name: "Noticed::Notification", dependent: :destroy

  COLOR_SCHEMES = { auto: "auto", light: "light", dark: "dark" }.freeze

  # Raised by a save that skips validation and changes `global_admin` without naming an allowed
  # source. A validated save fails on `global_admin_source` instead.
  class GlobalAdminSourceMissing < StandardError; end

  # Raised by a save that skips validation, names a source and sets `global_admin` to the value
  # its copy loaded, after another save changed the stored flag. A validated save fails on
  # `global_admin` instead.
  class GlobalAdminChangedElsewhere < StandardError; end

  GLOBAL_ADMIN_CHANGED_ELSEWHERE = "was changed by another save since this copy loaded, so this one would " \
                                   "change nothing: reload the account and try again"

  # Row lock for credential changes. Weaker than FOR UPDATE so that a foreign key
  # check, which takes FOR KEY SHARE, never waits on it. Grant, approval and refresh
  # inserts take this lock on purpose, to queue behind {#end_mcp_access!}.
  CREDENTIALS_LOCK = "FOR NO KEY UPDATE"

  # Where the next change to `global_admin` comes from: one of
  # {GlobalAdminChange::RECORDABLE_SOURCES}. Cleared after every save, by a validation that finds
  # an error, and by one run while the flag is unchanged: name it just before the save it is for.
  #
  # @return [String, nil]
  attr_accessor :global_admin_source

  validates :global_admin_source, inclusion: { in: GlobalAdminChange::RECORDABLE_SOURCES },
                                  allow_blank: true, if: :will_save_change_to_global_admin?
  validates :global_admin_source, presence: {
    message: "must name where this change to global_admin comes from: one of " \
             "#{GlobalAdminChange::RECORDABLE_SOURCES.join(', ')} (console for a change made by hand)"
  }, if: :will_save_change_to_global_admin?

  # A source applies only to the attempt it was named for: one that leaves the flag alone, or
  # fails validation, uses it up, so a later change has to name its own.
  before_validation :refuse_stale_global_admin, unless: :will_save_change_to_global_admin?
  before_validation -> { self.global_admin_source = nil }, unless: :will_save_change_to_global_admin?
  after_validation -> { self.global_admin_source = nil }, if: -> { errors.any? }

  # `update_column(s)`, `update_all`, `insert_all`, `upsert_all` and raw SQL skip these; see docs/architecture/domain-models.md.
  before_save :require_global_admin_source, if: :will_save_change_to_global_admin?
  before_save :read_stored_global_admin, if: :will_save_change_to_global_admin?
  before_save :raise_on_stale_global_admin, unless: :will_save_change_to_global_admin?
  after_save :record_global_admin_change

  # Auto follows the operating system. Personal and cross-tenant: a tenant
  # can't lock it.
  enum :color_scheme, COLOR_SCHEMES, default: :auto, prefix: true, validate: true

  # Include default devise modules. :validatable is included because email
  # uniqueness is now global (no tenant scope on User).
  devise :database_authenticatable, :registerable,
    :recoverable, :rememberable, :validatable,
    :omniauthable, omniauth_providers: [ :google_oauth2 ]

  # @return [Boolean] whether this user has global admin privileges
  def global_admin?
    global_admin
  end

  # Whether neither a live membership nor the global admin flag vouches for
  # this account. Provisioning that hands such an account to a person first
  # replaces its credentials.
  #
  # @return [Boolean]
  def unvouched?
    !global_admin? && ActsAsTenant.without_tenant { tenant_users.none? }
  end

  # Sets a new password and ends everything the old credentials opened, in one
  # transaction: sessions and remember-me cookies (Devise salts both from the
  # password digest), an outstanding reset link, the linked Google identity,
  # MCP access tokens and grants, and MCP calls awaiting approval.
  #
  # A new address ends each membership with no person that a leaver holding
  # the old one in that tenant refused, so the move can't admit it there
  # again. Every tenant the login belongs to is checked, linked or not, as a
  # link can be undone after the address is read. Every change of a login's
  # address comes through here. A caller that writes more addresses in the
  # same save passes its own +endings+ and runs them once it has written them
  # all.
  #
  # @param password [String] random unless an operator supplies one
  # @param email [String, nil] a new address, or nil to keep this one
  # @param endings [PersonlessMemberships::Endings, nil] the save's endings, run here when nil
  # @return [void]
  def replace_credentials!(password = SecureRandom.hex(24), email: nil, endings: nil)
    transaction do
      lock!(CREDENTIALS_LOCK)
      end_mcp_access!
      from = self.email
      candidates = email.nil? ? [] : tenants_with_memberships
      # The account row last, as clearing a unique column would block a code
      # exchange's foreign key check.
      update!(password:, password_confirmation: password, remember_created_at: nil,
              reset_password_token: nil, reset_password_sent_at: nil, provider: nil, uid: nil, **{ email: }.compact)
      if saved_change_to_email? && candidates.any?
        (endings || PersonlessMemberships::Endings.new).refused(id, from, candidates).then { it.run! unless endings }
      end
    end
  end

  # A domain reserved never to resolve, so a cleared address can't receive mail.
  CLEARED_EMAIL_DOMAIN = "forgotten.invalid"

  # Replaces the credentials and the address of a login no tenant still holds,
  # so nothing left on the row identifies the person, and their address can
  # find nothing here. Its login_address issues go with it.
  #
  # @param endings [PersonlessMemberships::Endings, nil] as {#replace_credentials!} takes it
  # @return [void]
  def clear_identity!(endings: nil)
    transaction do
      replace_credentials!(email: "#{SecureRandom.uuid}@#{CLEARED_EMAIL_DOMAIN}", endings:)
      HrisSyncIssue.remove_login_rows(user_id: id)
    end
  end

  # Whether the account may act in a tenant: MCP consent offers only these
  # tenants and MCP calls answer only for them. A global admin is no exception.
  #
  # @param tenant [Tenant, String] a tenant or its id
  # @return [Boolean]
  def admitted_to?(tenant)
    ActiveRecord::Base.uncached { ActsAsTenant.without_tenant { tenants.exists?(id: tenant) } }
  end

  # Raised by {#end_mcp_access!} outside a transaction, where its lock would end at once.
  class NoTransaction < StandardError; end

  # The person a Google sign-in matched has left, or no longer carries its
  # address, since the lookup.
  class PersonChanged < StandardError; end

  # Revokes the account's MCP grants and tokens and rejects its calls awaiting
  # approval, in every tenant or in one. Takes {CREDENTIALS_LOCK} on the account
  # first, so the revocation queues behind a grant or token insert, and must run
  # inside the transaction that changes the account.
  #
  # @param tenant [Tenant, nil] only this tenant's grants, tokens and approvals
  # @return [void]
  # @raise [NoTransaction] outside a transaction
  def end_mcp_access!(tenant: nil)
    raise NoTransaction, "end_mcp_access! must run inside a transaction" unless self.class.connection.current_transaction.joinable?

    # A fresh query, as lock! refuses a record with unsaved changes.
    self.class.lock(CREDENTIALS_LOCK).where(id:).pick(:id)
    now = Time.current
    within = ->(scope) { tenant ? scope.where(tenant_id: tenant.id) : scope }
    # A stamp ahead of this clock counts as live until it passes, so it is moved to now.
    live = ->(model) { within.(model.where(resource_owner_id: id).where("revoked_at IS NULL OR revoked_at > ?", now)) }
    # Grants before tokens, so a code exchange holding its grant commits its
    # token before the tokens are revoked.
    live.(Mcp::AccessGrant).update_all(revoked_at: now)
    live.(Mcp::AccessToken).update_all(revoked_at: now)
    ActsAsTenant.without_tenant do
      within.(Mcp::PendingApproval.pending.where(user_id: id)).update_all(status: :rejected, updated_at: now)
    end
  end

  # Completes a reset under the lock {#replace_credentials!} takes, and ends the
  # account's MCP access with the old password. Devise loads the account before
  # this runs, so a reset token is read again under the lock, and a link a
  # replacement ended meanwhile is refused. A reset that fails revokes nothing.
  #
  # @param new_password [String]
  # @param new_password_confirmation [String]
  # @return [Boolean] whether the password was saved
  def reset_password(new_password, new_password_confirmation)
    loaded_token = reset_password_token_in_database
    saved = false

    # Its own savepoint, so a failed reset inside a caller's transaction still revokes nothing.
    transaction(requires_new: true) do
      locked_token = self.class.lock(CREDENTIALS_LOCK).where(id:).pick(:reset_password_token)
      if loaded_token.present? && locked_token != loaded_token
        errors.add(:reset_password_token, :invalid)
        raise ActiveRecord::Rollback
      end

      if address_disputed?
        errors.add(:base, :needs_attention)
        raise ActiveRecord::Rollback
      end

      end_mcp_access!
      saved = super
      raise ActiveRecord::Rollback unless saved
    end
    saved
  end

  # Drops a source named for a save that never reached the audit, such as one that failed validation.
  #
  # @return [User]
  def reload(*)
    @address_held_by_another = nil
    @access_ended = nil
    super.tap { self.global_admin_source = nil }
  end

  # Whether a person other than the one this login is linked to holds its
  # address, in a tenant the login is linked into. Asked on every request, so
  # it is one query, held for the life of this object while its address stays.
  #
  # @param tenant [Tenant, nil] only that tenant; nil for every tenant
  # @return [Boolean]
  def address_held_by_another?(tenant: nil)
    return holder_of_address_in(tenant).exists? if tenant
    return @address_held_by_another.last if @address_held_by_another&.first == email

    held = holder_of_address_in(nil).exists?
    @address_held_by_another = [ email, held ]
    held
  end

  # Whether this login's address no longer matches a person it is linked to,
  # or another person holds it. Sign-in and reset by address refuse such a
  # login, and provisioning leaves it alone, until its address is settled.
  #
  # @return [Boolean]
  def address_disputed?
    address_held_by_another? || ActsAsTenant.without_tenant do
      TenantUser.where(user_id: id).joins(:person).where(people: { forgotten_at: nil })
        .where("lower(people.email) IS DISTINCT FROM ?", email).exists?
    end
  end

  # Devise asks this when a session is opened and on every request after. A
  # session isn't held to one tenant, so a clash in any tenant refuses it.
  #
  # @return [Boolean]
  def active_for_authentication?
    super && !address_held_by_another? && !access_ended?
  end

  # @return [Symbol]
  def inactive_message
    return :account_needs_attention if address_held_by_another?
    return :access_ended if access_ended?

    super
  end

  # Whether every tenant this login belongs to has recorded its person as
  # left. A login with no membership yet, and a global admin, keep their
  # access. Asked on every request, so it is one query, held for the life of
  # this object.
  #
  # @return [Boolean]
  def access_ended?
    return false if global_admin?
    return @access_ended unless @access_ended.nil?

    @access_ended = ActsAsTenant.without_tenant do
      User.where(id: id)
        .where(TenantUser.where(user_id: id).arel.exists)
        .where.not(TenantUser.admitted.where(user_id: id).arel.exists)
        .exists?
    end
  end

  # The reset form's lookup. It queues the reset rather than sending it, so the
  # request makes no token and sends no mail, and a failed enqueue answers as
  # an unknown address does.
  #
  # @param attributes [Hash] the typed address
  # @return [User] the account, or a new record carrying the lookup's errors
  def self.send_reset_password_instructions(attributes = {})
    recoverable = find_or_initialize_with_errors(reset_password_keys, attributes, :not_found)
    if recoverable.persisted?
      Users::ResetPasswordInstructionsJob.perform_later(recoverable, recoverable.credentials_stamp) do |job|
        raise job.enqueue_error if job.enqueue_error
      end
    end
    recoverable
  rescue StandardError => e
    Rails.error.report(e, handled: true, context: { user_id: recoverable&.id })
    recoverable
  end

  # Sends nothing while the address is disputed. The reset form gives its usual
  # answer, so it never says an account holds the address.
  #
  # @return [String, nil] the raw token, nil when nothing was sent
  def send_reset_password_instructions
    return super unless address_disputed?

    nil
  end

  # Sends the reset a request queued, unless the account's address or password
  # changed since, as a credentials replacement ends every reset link.
  #
  # @param stamp [String] {#credentials_stamp} when the reset was requested
  # @return [String, nil] the raw token, nil when nothing was sent
  def send_requested_reset_password_instructions(stamp)
    token = transaction do
      lock!(CREDENTIALS_LOCK)
      next unless credentials_stamp == stamp && !address_disputed?

      set_reset_password_token
    end
    send_reset_password_instructions_notification(token) if token
    token
  end

  # An HMAC of the address and password hash, keyed from the app's secret, so
  # it changes whenever either does and nobody reading the job table can
  # recover or test a guess at either.
  #
  # @return [String]
  def credentials_stamp
    key = Rails.application.key_generator.generate_key("users/credentials_stamp")
    OpenSSL::HMAC.hexdigest("SHA256", key, "#{email}\0#{encrypted_password}")
  end

  # The value for `<html data-scheme>`: the explicit choice, or nil for Auto
  # so the page follows the operating system.
  #
  # @return [String, nil] "light", "dark" or nil
  def data_scheme
    color_scheme unless color_scheme_auto?
  end

  # Whether this user wants notifications of the given type delivered over the
  # given channel. Resolves the user's stored overrides against the
  # code-defined defaults in {NotificationType}.
  #
  # @param type_key [Symbol, String] a NotificationType key (e.g. :evidence_requested)
  # @param channel [Symbol, String] one of NotificationType::CHANNELS
  # @return [Boolean]
  def notifies_via?(type_key, channel)
    NotificationType.enabled?(notification_preferences, type_key, channel)
  end

  # Merge explicit channel overrides for one notification type into the stored
  # preferences and persist. Only known channels are written; values cast to
  # booleans. Used by the notification settings UI.
  #
  # @param type_key [Symbol, String]
  # @param channels [Hash{Symbol,String=>Boolean}] channel => enabled
  # @return [Boolean] whether the save succeeded
  def update_notification_preference(type_key, channels)
    return false unless NotificationType.exists?(type_key)

    bool = ActiveModel::Type::Boolean.new
    overrides = channels.to_h.each_with_object({}) do |(channel, enabled), acc|
      next unless NotificationType::CHANNELS.include?(channel.to_sym)

      acc[channel.to_s] = bool.cast(enabled) || false
    end

    # Merge at the channel level so updating one channel (or the settings UI,
    # which submits only the in-app/slack channels) doesn't drop a previously
    # set override on another channel (e.g. an email override set via MCP).
    existing = notification_preferences[type_key.to_s] || {}
    merged = notification_preferences.merge(type_key.to_s => existing.merge(overrides))
    update(notification_preferences: merged)
  end

  # Resolve a Google OmniAuth payload into a signed-in-able User.
  #
  # Returns either `[user, nil]` on success or `[nil, reason]` on refusal.
  # Reasons: `:email_unverified`, `:no_matching_account`, `:invalid_payload`,
  # `:account_needs_attention`.
  #
  # Provisioning rules (see docs/guidelines/authorization.md and the plan):
  # - Refuse unless Google reports the email as verified.
  # - Existing User by `provider/uid` → return as-is.
  # - Existing User by email → backfill `provider`/`uid`; one with no membership
  #   first gets fresh credentials ({#replace_credentials!}). One whose address
  #   is disputed ({#address_disputed?}) is refused.
  # - No User but an admitted Person matches across any tenant → create both User and
  #   the linking TenantUser so the new identity lands in a usable tenant. A
  #   forgotten person rolls both back, and the lookup runs again without them.
  #   Provisioning locks the person and checks the address again before it
  #   creates a login.
  # - Otherwise refuse.
  #
  # @param auth [OmniAuth::AuthHash]
  # @param refused [Array<String>] ids of people already found forgotten, left out of the lookup
  # @param changed [Array<String>] ids of people found changed once already
  # @return [Array(User, nil), Array(nil, Symbol)]
  def self.from_google_omniauth(auth, refused: [], changed: [])
    return [ nil, :invalid_payload ] if auth.blank? || auth.uid.blank? || auth.info&.email.blank?
    return [ nil, :email_unverified ] unless google_email_verified?(auth)

    email = normalised_email(auth.info.email)

    by_provider = find_by(provider: auth.provider, uid: auth.uid)
    return [ by_provider, nil ] if by_provider

    disputed = false
    by_email = transaction do
      lock_by_email(email)&.tap do |account|
        next disputed = true if account.address_disputed?

        account.replace_credentials! if account.unvouched?
        account.update!(provider: auth.provider, uid: auth.uid) if account.provider.blank?
      end
    end
    return [ nil, :account_needs_attention ] if disputed
    return [ by_email, nil ] if by_email

    person = ActsAsTenant.without_tenant do
      Person.admitted.where("LOWER(email) = ?", email).where.not(id: refused).order(:created_at).first
    end
    return [ nil, :no_matching_account ] if person.nil?

    begin
      [ provision_from_person!(person, auth), nil ]
    rescue ActiveRecord::RecordNotUnique
      # A concurrent Google sign-in for the same email won the race;
      # re-resolve and link instead of failing.
      from_google_omniauth(auth, refused:, changed:)
    rescue AccountGrants::Aggregate::PersonForgotten, AccountGrants::Aggregate::PersonLeft
      # The account and its membership roll back. Leaving this person out
      # makes each pass try a different one, so the lookup ends.
      from_google_omniauth(auth, refused: [ *refused, person.id ], changed:)
    rescue PersonChanged
      # The person may still be found, or another may now carry the address,
      # so the lookup runs once more. A second change ends it.
      return [ nil, :no_matching_account ] if changed.include?(person.id)

      from_google_omniauth(auth, refused:, changed: [ *changed, person.id ])
    end
  end

  # Finds the account for an address and takes its credentials lock. Nil when
  # there is none, or when it was deleted or a forget cleared its address while
  # the lock was awaited.
  #
  # @param address [String] an email, normalised here as Devise stores it
  # @return [User, nil]
  # @raise [NoTransaction] outside a transaction, where its lock would end at once
  def self.lock_by_email(address)
    raise NoTransaction, "lock_by_email must run inside a transaction" unless connection.current_transaction.joinable?

    address = normalised_email(address)
    account = find_by(email: address)
    account if account&.lock!(CREDENTIALS_LOCK)&.email == address
  rescue ActiveRecord::RecordNotFound
    nil
  end

  # @param address [String, nil]
  # @return [String, nil] the address as Devise stores it
  def self.normalised_email(address)
    devise_parameter_filter.filter(email: address)[:email]
  end

  def self.google_email_verified?(auth)
    info_flag = auth.info["email_verified"] if auth.info.respond_to?(:[])
    raw_flag = auth.extra&.raw_info&.[]("email_verified") || auth.extra&.raw_info&.email_verified
    [ info_flag, raw_flag ].any? { |f| f == true || f == "true" }
  end

  # Locks the person, then creates the login, then links it under the grants
  # lock, and takes no login's lock before the person's. The person is read
  # again under that lock, so a change to their address or a leaving that
  # committed meanwhile is seen before anything is created.
  def self.provision_from_person!(person, auth)
    address = normalised_email(auth.info.email)
    transaction do
      current = ActsAsTenant.with_tenant(person.tenant) { Person.lock.find_by(id: person.id) }
      raise PersonChanged unless current&.admitted? && current.email.to_s.casecmp?(address)

      user = create!(
        email: address,
        password: SecureRandom.hex(24),
        provider: auth.provider,
        uid: auth.uid
      )
      ActsAsTenant.with_tenant(person.tenant) do
        account = TenantUser.create!(tenant: person.tenant, user: user, role: :member)
        link_provisioned(account, person)
        AccountGrants::CommandHandler.new.record_new_account(account)
      end
      user
    end
  end

  # A link another account holds writes nothing, so the account is created
  # unlinked and sign-in goes ahead; its person stays with whoever holds them.
  # A forgotten person raises instead, rolling the new account back.
  def self.link_provisioned(account, person)
    account.link_to!(person, match: :provisioned)
  rescue AccountGrants::Aggregate::LinkTaken => e
    Rails.logger.warn("provisioned TenantUser #{account.id} left unlinked: #{e.class}")
  end

  private_class_method :google_email_verified?, :provision_from_person!, :link_provisioned

  private

  def tenants_with_memberships
    Tenant.where(id: TenantUser.unscoped.where(user_id: id, forgotten_at: nil).select(:tenant_id)).to_a
  end

  # For a save that skips validation. Holds the source to the list the audit row accepts, before the
  # write, so the row can't fail after the flag is written and leave an outer transaction to commit it.
  def require_global_admin_source
    return if GlobalAdminChange::RECORDABLE_SOURCES.include?(global_admin_source)

    if global_admin_source.present?
      raise GlobalAdminSourceMissing,
            "#{global_admin_source.inspect} is not a source the audit records: set global_admin_source to one of " \
            "#{GlobalAdminChange::RECORDABLE_SOURCES.join(', ')} before saving (console for a change made by hand)."
    end

    raise GlobalAdminSourceMissing,
          "Name where this change to global_admin comes from: set global_admin_source to one of " \
          "#{GlobalAdminChange::RECORDABLE_SOURCES.join(', ')} before saving (console for a change made by hand)."
  end

  # A copy loaded before another save changed the flag still sees its own change. Locking the row
  # until commit makes a second writer wait and read the flag the first one wrote. Set on every
  # save that changes the flag, so a value read by a failed save can't reach the next one.
  def read_stored_global_admin
    @global_admin_stored = nil
    return if new_record?

    @global_admin_stored = self.class.where(id:).lock.pick(:global_admin)
    raise ActiveRecord::RecordNotFound.new("#{self.class} #{id} no longer exists", self.class.name, :id, id) if @global_admin_stored.nil?
  end

  # A copy that names a source and sets the flag it loaded sees no change, so the save would
  # write nothing. When another save changed the stored flag since, that copy means to set it
  # back, and returning true would tell it the flag is set.
  #
  # @return [Boolean]
  def global_admin_changed_elsewhere?
    return false if global_admin_source.blank? || new_record?

    stored = self.class.where(id:).lock.pick(:global_admin)
    raise ActiveRecord::RecordNotFound.new("#{self.class} #{id} no longer exists", self.class.name, :id, id) if stored.nil?

    stored != global_admin
  end

  def refuse_stale_global_admin
    return unless global_admin_changed_elsewhere?

    errors.add(:global_admin, GLOBAL_ADMIN_CHANGED_ELSEWHERE)
    self.global_admin_source = nil
    throw :abort
  end

  def raise_on_stale_global_admin
    return unless global_admin_changed_elsewhere?

    self.global_admin_source = nil
    raise GlobalAdminChangedElsewhere, "global_admin #{GLOBAL_ADMIN_CHANGED_ELSEWHERE}."
  end

  # Records only a change to the stored flag. Clears the source after every save, so a source
  # named for a save that left the flag alone can't be recorded against a later change.
  def record_global_admin_change
    return unless saved_change_to_global_admin? && @global_admin_stored != global_admin

    GlobalAdminChange.create!(user_id: id, global_admin:, source: global_admin_source)
  ensure
    @global_admin_stored = nil
    self.global_admin_source = nil
  end

  def holder_of_address_in(tenant)
    ActsAsTenant.without_tenant do
      links = TenantUser.where(user_id: id).where.not(person_id: nil)
      links = links.where(tenant_id: tenant.id) if tenant
      links.joins("JOIN people others ON others.tenant_id = tenant_users.tenant_id AND others.id <> tenant_users.person_id")
        .where(others: { forgotten_at: nil }).where("lower(others.email) = ?", email)
    end
  end
end
