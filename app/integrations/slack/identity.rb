# frozen_string_literal: true

# Who a Slack user is in Espalia: the tenant whose workspace the request
# came from, and the membership behind the Slack user — by the id cached on
# `TenantUser.slack_user_id`, else by the email Slack holds for them. The
# cache is filled on the way through, the same column the outbound DM
# delivery fills, so the two directions agree.
#
# Three outcomes, and the caller decides what to say for each:
#
# - {#member?} — a TenantUser with a Person: act as them.
# - {#person_only?} — a Person with that email (HRIS-imported) but no account
#   yet: they have to sign in once; see Evidence::DraftsController.
# - neither — no Espalia identity for the Slack email, or the workspace is
#   not connected.
class Slack::Identity
  # How long a Slack user who resolved to no one is remembered, so their next
  # events skip `users.info` and spare the workspace's rate limit.
  MISS_WINDOW = 15.minutes

  # @return [Tenant, nil]
  attr_reader :tenant
  # @return [TenantUser, nil]
  attr_reader :tenant_user
  # @return [Person, nil]
  attr_reader :person
  # @return [String, nil] the email Slack holds for the user
  attr_reader :email

  # @param team_id [String] the workspace the request came from
  # @param slack_user_id [String]
  # @param client [Slack::Client, nil] injectable for tests
  # @return [Slack::Identity]
  def self.resolve(team_id:, slack_user_id:, client: nil)
    # A nil id would match any membership with no cached Slack id, and act as them.
    return new(tenant: nil) if team_id.blank? || slack_user_id.blank?

    tenant = Tenant.find_by(slack_team_id: team_id)
    return new(tenant: nil) if tenant.nil? || !tenant.slack_connected?

    ActsAsTenant.with_tenant(tenant) do
      membership = TenantUser.admitted.find_by(slack_user_id: slack_user_id)
      return new(tenant: tenant, tenant_user: membership, person: person_of(membership)) if membership

      miss_key = miss_key(tenant, team_id, slack_user_id)
      if (miss = Rails.cache.read(miss_key))
        return new(tenant: tenant) unless anyone_with?(miss[:email])

        Rails.cache.delete(miss_key)
      end

      email = (client || Slack::Client.new(bot_token: tenant.slack_bot_token)).user_email(slack_user_id)
      if email.blank?
        remember_miss(miss_key, email: nil)
        return new(tenant: tenant)
      end

      membership = membership_for(email)
      if membership
        membership.update_column(:slack_user_id, slack_user_id)
        new(tenant: tenant, tenant_user: membership, person: person_of(membership), email: email)
      else
        person = person_for(email)
        remember_miss(miss_key, email: email) if person.nil?
        new(tenant: tenant, person: person, email: email)
      end
    end
  end

  # A member whose link was refused acts as no one, so the request is declined
  # rather than raising.
  def self.person_of(membership)
    membership.person || membership.ensure_person!
  rescue AccountGrants::Aggregate::LinkRefused => e
    Rails.logger.warn("Slack identity: link refused for TenantUser #{membership.id}: #{e.class}")
    nil
  end
  private_class_method :person_of

  def self.membership_for(email)
    user = User.find_by("LOWER(email) = ?", email.downcase)
    user && TenantUser.admitted.find_by(user_id: user.id)
  end
  private_class_method :membership_for

  def self.person_for(email)
    Person.admitted.where("LOWER(email) = ?", email.downcase).first
  end
  private_class_method :person_for

  # A remembered email is checked against Espalia again, so someone who joins
  # inside the window resolves on their next event. The match itself is made
  # on a fresh `users.info`, never on the remembered address.
  def self.anyone_with?(email)
    email.present? && (membership_for(email).present? || person_for(email).present?)
  end
  private_class_method :anyone_with?

  # The value holds a non-member's email, so it is written with an expiry the
  # cache store enforces, and never logged.
  def self.remember_miss(key, email:)
    Rails.cache.write(key, { email: email }, expires_in: MISS_WINDOW)
  end
  private_class_method :remember_miss

  def self.miss_key(tenant, team_id, slack_user_id)
    [ "slack-identity-miss", tenant.id, team_id, slack_user_id ].join("/")
  end
  private_class_method :miss_key

  def initialize(tenant:, tenant_user: nil, person: nil, email: nil)
    @tenant = tenant
    @tenant_user = tenant_user
    @person = person
    @email = email
  end

  # @return [Boolean] the workspace maps to a connected tenant
  def connected? = tenant.present?

  # @return [Boolean] a signed-up member who can act now
  def member? = tenant_user.present? && person.present?

  # @return [Boolean] known to HRIS but never signed in
  def person_only? = tenant_user.nil? && person.present?

  # @return [Boolean] may open the modal and pick a recipient — a member acts
  #   now, a person-only giver's submission becomes a draft
  def can_give? = member? || person_only?

  # @return [AuthorizationContext] for Operations, built like the MCP server's
  def authorization_context
    AuthorizationContext.new(user: tenant_user.user, tenant_user: tenant_user, person: person)
  end
end
