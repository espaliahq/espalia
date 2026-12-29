# frozen_string_literal: true

# Represents an organisation using Espalia.
#
# Tenants are the root of the multi-tenancy model. All user and domain data
# is scoped to a tenant via acts_as_tenant row-level isolation.
#
# @example
#   tenant = Tenant.create!(name: "ACME Corp", slug: "acme-corp")
#
class Tenant < ApplicationRecord
  include Themeable

  FEEDBACK_EXCHANGE_MIN_SECRET_LENGTH = 32
  KNOWN_ZONES = TZInfo::Timezone.all_identifiers.to_set.freeze

  # A hostname for custom_domain (#660): dot-separated labels, each 1-63
  # chars, ending in a TLD.
  CUSTOM_DOMAIN_FORMAT = /\A(?=.{4,253}\z)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}\z/

  has_many :tenant_users, -> { unscope(where: :forgotten_at) }, dependent: :destroy, inverse_of: :tenant
  has_many :users, through: :tenant_users
  has_many :people, dependent: :destroy
  has_many :setting_changes, class_name: "TenantSettingChange", inverse_of: false

  # The HRIS integration. The config is plain settings; the credentials are
  # encrypted JSON: { service_user_id:, api_token:, webhook_secret: }.
  attribute :hris_config, HrisConfig.to_type, default: -> { HrisConfig.new }
  serialize :hris_credentials, coder: JSON
  encrypts :hris_credentials

  # The model behind AI features. The config is plain settings; the credentials
  # are encrypted JSON: { api_key: }.
  attribute :ai_config, AiModelConfig.to_type, default: -> { AiModelConfig.new }
  serialize :ai_credentials, coder: JSON
  encrypts :ai_credentials

  # Feedback exchange with a peer system. The config is plain settings; the
  # credentials are the two signing secrets, encrypted JSON:
  # { outbound_secret:, inbound_secret:, previous_inbound_secret:, previous_rotated_at: }.
  attribute :feedback_exchange_config, FeedbackExchangeConfig.to_type, default: -> { FeedbackExchangeConfig.new }
  serialize :feedback_exchange_credentials, coder: JSON
  encrypts :feedback_exchange_credentials

  # The Org Graph's settings, such as when a fact Espalia holds goes stale.
  attribute :org_graph_config, OrgGraphConfig.to_type, default: -> { OrgGraphConfig.new }

  # Comparing a person with their level: on or off, the smallest group, and
  # how often the group scores are taken.
  attribute :comparison_config, ComparisonConfig.to_type, default: -> { ComparisonConfig.new }

  # `update_column`, `update_all` and raw SQL skip this; see docs/architecture/domain-models.md.
  after_save :record_setting_changes
  after_rollback { @setting_history = nil }

  # Slack bot credentials for this workspace, set when a tenant admin installs
  # the Espalia Slack app. Encrypted JSON: { bot_token:, team_name:, installed_by: }.
  serialize :slack_credentials, coder: JSON
  encrypts :slack_credentials

  # Whether the Org Graph person streams write this tenant's `job_title`,
  # `manager_id` and `status` (story 1.4). The HRIS sync refuses a tenant that
  # isn't cut over, so nothing else writes them.
  #
  # @return [Boolean]
  def org_graph_people_projected?
    org_graph_people_projected_at.present?
  end

  # Whether Person Development takes this tenant's framework assignments and
  # reporting managers from the Org Graph, rather than the HRIS sync (9.1).
  #
  # @return [Boolean]
  def person_development_fed?
    person_development_fed_at.present?
  end

  # Whether the next HRIS sync is this tenant's first: none has finished, no
  # one came from an HRIS, and nothing is cut over to the Org Graph. That
  # sync cuts the tenant over before it writes anyone, so no sync runs unfed.
  # A tenant whose people the Org Graph already writes is never offered it.
  #
  # @return [Boolean]
  def hris_first_sync?
    hris_config.last_synced_at.nil? && !org_graph_people_projected? && !person_development_fed? &&
      !Person.unscoped.where(tenant_id: id).hris_managed.exists?
  end

  # Why this tenant's first HRIS sync last stopped, while it is still to come.
  #
  # @return [String, nil] one of {HrisConfig::FIRST_SYNC_STOPS}
  def hris_first_sync_stopped
    hris_config.first_sync_stopped if hris_first_sync?
  end

  # Records that a first HRIS sync stopped without writing anyone, on a
  # freshly locked row so mappings an admin saved meanwhile are kept.
  #
  # @param reason [String] one of {HrisConfig::FIRST_SYNC_STOPS}
  # @return [void]
  def note_hris_first_sync_stopped!(reason)
    with_lock do
      hris_config.first_sync_stopped = reason
      hris_config.first_sync_stopped_at = Time.current
      save!
    end
  end

  # Whether feedback recorded here is sent to the model for placement
  # suggestions. Off until the data-handling decision (plan D2) is made, and
  # never switched on by seeds. The switch lives in {#ai_config}; a tenant
  # that was switched on under the earlier `settings` key stays on until its
  # admin saves the AI model card (see {#legacy_evidence_suggestions_enabled?}).
  #
  # @return [Boolean]
  def evidence_suggestions_enabled?
    ai_config.suggestions_enabled? || legacy_evidence_suggestions_enabled?
  end

  # One-release reader for the switch and model id that placement suggestions
  # kept in `settings` before the AI model card existed. Remove once every
  # tenant has been saved through the card.
  #
  # @return [Boolean]
  def legacy_evidence_suggestions_enabled?
    ActiveModel::Type::Boolean.new.cast(settings&.dig("evidence_suggestions_enabled")) || false
  end

  # @return [String, nil]
  def legacy_evidence_suggestions_model
    settings&.dig("evidence_suggestions_model").presence
  end

  # {#ai_config} with the legacy switch and model id folded in, which is what
  # requests are built from and what the card's form starts from.
  #
  # @return [AiModelConfig]
  def effective_ai_config
    AiModelConfig.new(ai_config.attributes.merge(
      "suggestions_enabled" => evidence_suggestions_enabled?,
      "model" => ai_config.model.presence || legacy_evidence_suggestions_model
    ))
  end

  # The AI model's API key wrapped so no accessor can print it.
  #
  # @return [AiModelCredentials]
  def ai_secrets
    AiModelCredentials.new(ai_credentials)
  end

  # The key requests are made with: the one stored through the AI model card.
  # There is no fallback — a tenant still on the legacy switch has no key until
  # its admin saves one through the card.
  #
  # @return [String, nil]
  def ai_api_key
    ai_secrets.api_key
  end

  # Save the AI model settings and key in one write. Unlisted settings keep
  # their value, and a blank key keeps the stored one, so a form that never
  # echoes the key can be saved without retyping it.
  #
  # Two things refuse a save outright, because either would otherwise fail
  # silently later: pointing a stored key at a different provider or address
  # without entering it again (the key would go to a host its owner never
  # chose), and switching suggestions on with no key at all.
  #
  # Saving through the card is the move off the legacy `settings` switch: the
  # old keys are dropped, so the card's switch is the only one left, and so is
  # the deployment-wide key those tenants used.
  #
  # @param settings [Hash] AiModelConfig attributes to change
  # @param api_key [String, nil]
  # @raise [ActiveRecord::RecordInvalid] when the settings do not validate
  # @return [Boolean]
  def update_ai_model!(settings: {}, api_key: nil)
    # A refused or failed save leaves its assignments behind, and a locked
    # reload refuses unsaved changes: start from what is stored.
    restore_attributes(%w[ai_config ai_credentials settings])
    errors.clear
    with_lock do
      previous = ai_config
      credentials = (ai_credentials.is_a?(Hash) ? ai_credentials : {}).dup
      stored_key = credentials["api_key"].presence
      new_key = api_key.strip.presence if api_key.is_a?(String)
      on_legacy_key = legacy_evidence_suggestions_enabled? && stored_key.nil?
      credentials["api_key"] = new_key if new_key

      assign_attributes(
        ai_config: AiModelConfig.new(previous.attributes.merge(settings.stringify_keys)),
        ai_credentials: credentials.presence,
        settings: self.settings.to_h.except("evidence_suggestions_enabled", "evidence_suggestions_model")
      )
      reject_unsafe_ai_model!(previous: previous, stored_key: stored_key, new_key: new_key, on_legacy_key: on_legacy_key)
      save!
    end
  end

  # The word this tenant uses for each performance state. The state itself
  # is scoring policy and stays internal; the word is culture (#415). A
  # blank value falls back to the shipped default — see
  # {Views::Assessments::StateLabels}, the one reader.
  STATE_LABEL_ATTRIBUTES = %i[
    underperforming_label progressing_label performing_label mastering_label eligible_label
  ].freeze

  # Long enough for "Exceeding expectations", short enough to stay a badge:
  # every surface renders these as an eyebrow beside a number, never in the
  # middle of a sentence.
  STATE_LABEL_MAX_LENGTH = 24

  translates(*STATE_LABEL_ATTRIBUTES)

  # `normalizes` only reaches real AR attributes, and json_translate's are
  # methods over a jsonb column — so the strip is a callback. Without it a
  # label of spaces is neither blank (the fallback never fires) nor a word
  # (it renders as an empty badge).
  before_validation :strip_state_labels

  normalizes :slug, with: ->(s) { s.downcase.strip.gsub(/[^a-z0-9-]/, "-").gsub(/-+/, "-").delete_prefix("-").delete_suffix("-") }
  normalizes :custom_domain, with: ->(d) { d.to_s.downcase.strip.presence }

  validates :name, presence: true
  validates :slug, presence: true, uniqueness: true,
    format: { with: /\A[a-z0-9-]+\z/, message: "must contain only lowercase letters, numbers, and dashes" }
  validates :custom_domain, uniqueness: true,
    format: { with: CUSTOM_DOMAIN_FORMAT, message: "must be a hostname like growth.example.com" },
    allow_nil: true
  validate :custom_domain_is_not_the_instance_host
  validates(*STATE_LABEL_ATTRIBUTES, length: { maximum: STATE_LABEL_MAX_LENGTH }, allow_blank: true)
  validates :hris_config, store_model: true
  validates :ai_config, store_model: true
  validates :feedback_exchange_config, store_model: true
  validates :org_graph_config, store_model: true
  validates :comparison_config, store_model: true
  validate :time_zone_is_known, if: :time_zone_changed?
  before_validation :sync_feedback_exchange_key_ids, if: :feedback_exchange_credentials_changed?
  validate :feedback_exchange_inbound_secret_is_ours, if: :feedback_exchange_credentials_changed?
  validate :feedback_exchange_secrets_are_strong, if: :feedback_exchange_credentials_changed?

  # The zone names the settings page offers, as IANA identifiers: "UTC" first,
  # then each zone Rails names, once. A tenant may hold any zone TZInfo knows.
  #
  # @return [Array<String>]
  def self.time_zone_names
    @time_zone_names ||= [ "UTC", *ActiveSupport::TimeZone.all.map { it.tzinfo.name } ].uniq.freeze
  end

  # @param name [String]
  # @return [Boolean] whether TZInfo knows it as an IANA identifier
  def self.time_zone_known?(name) = KNOWN_ZONES.include?(name)

  # A tenant's name, read in the same query as whether it still admits the
  # reader, so a reader it no longer admits never learns it.
  #
  # @param tenant_id [String]
  # @param user [User] the reader
  # @return [String, nil] nil once the tenant is gone or no longer admits the reader
  def self.name_admitting(tenant_id, user)
    ActsAsTenant.without_tenant do
      where(id: tenant_id).where(id: TenantUser.admitted.where(user_id: user.id).select(:tenant_id)).pick(:name)
    end
  end

  # Today's date where the tenant works: the one answer to "what is today"
  # for a business date. Timestamps stay UTC; only the calendar day moves.
  #
  # @param at [Time] the moment to read the date at
  # @return [Date]
  def today(at: Time.current) = at.in_time_zone(working_zone).to_date

  # The stored zone, or UTC when TZInfo has since dropped it, so today still
  # reads and the settings page still opens to replace it.
  #
  # @return [String]
  def working_zone = self.class.time_zone_known?(time_zone) ? time_zone : "UTC"

  # The last moment of a past day where the tenant worked then: in the zone in
  # force at the end of that day, so a later change of zone doesn't move it.
  # A day still open when the zone changed ends no earlier than the change, so
  # the result can be the instant of the change itself.
  # Never before the end of the day before, as a zone moved by more than a day
  # would otherwise end a day before the one ahead of it.
  #
  # @param date [Date]
  # @return [ActiveSupport::TimeWithZone]
  def end_of_day_then(date) = [ end_in_zone_then(date.prev_day), end_in_zone_then(date) ].max

  # The day an instant fell on where the tenant worked then: the day whose
  # end_of_day_then is the first at or after it, so a label names the day a
  # window bounded by end_of_day_then counted it in.
  #
  # @param at [Time]
  # @return [Date]
  def day_then(at)
    day = today(at:)
    day = day.prev_day while at <= end_of_day_then(day.prev_day)
    day = day.next_day while at > end_of_day_then(day)
    day
  end

  # The zone whose calendar showed day_then(at) at that instant, so a clock
  # time beside a day_then label agrees with it. Usually the zone in force
  # then; on the day of a change, the zone it replaced while that zone's day
  # is still open. A change between zones more than a day apart can leave
  # none showing that day; then the zone in force, and the clock's date differs.
  #
  # @param at [Time]
  # @return [String]
  def zone_then(at)
    day = day_then(at)
    zones = zones_during(end_of_day_then(day.prev_day), at)
    zones.find { |zone| at.in_time_zone(zone).to_date == day } || zones.first
  end

  # Drops the setting history read before, so the next read sees changes made since.
  #
  # @return [Tenant]
  def reload(*)
    super.tap { @setting_history = nil }
  end

  # The current tenant's today, for code that runs inside a tenant.
  #
  # @return [Date]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.today = current!.today

  # The current tenant's end of a past day, in the zone in force then.
  #
  # @param date [Date]
  # @return [ActiveSupport::TimeWithZone]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.end_of_day_then(date) = current!.end_of_day_then(date)

  # @return [Tenant]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.current! = ActsAsTenant.current_tenant || raise(ActsAsTenant::Errors::NoTenantSet)

  # The feedback exchange's signing secrets, wrapped so no accessor can print a value.
  #
  # @return [FeedbackExchangeSecrets]
  def feedback_exchange_secrets
    FeedbackExchangeSecrets.new(feedback_exchange_credentials)
  end

  # Save the feedback exchange settings and secrets in one write. Unlisted settings
  # keep their value. A blank secret keeps the stored one, so a form that never echoes
  # a secret can be saved without retyping it. Replacing the inbound secret keeps the
  # old one as the previous secret, which still verifies for 24 hours (protocol §6).
  #
  # The row is locked and reloaded first, so sync state a job wrote since this tenant
  # was loaded (the cursors, `last_synced_at`) is kept, not overwritten.
  #
  # @param settings [Hash] FeedbackExchangeConfig attributes to change
  # @param outbound_secret [String, nil]
  # @param inbound_secret [String, nil]
  # @raise [ActiveRecord::RecordInvalid] when the settings do not validate
  # @return [Boolean]
  def update_feedback_exchange!(settings: {}, outbound_secret: nil, inbound_secret: nil)
    # A save that failed validation leaves its assignments behind, and a locked
    # reload refuses unsaved changes: start from what is stored.
    restore_attributes(%w[feedback_exchange_config feedback_exchange_credentials inbound_key_id previous_inbound_key_id])
    with_lock do
      credentials = (feedback_exchange_credentials.is_a?(Hash) ? feedback_exchange_credentials : {}).dup
      credentials["outbound_secret"] = outbound_secret.strip if outbound_secret.present?
      if inbound_secret.present? && inbound_secret.strip != credentials["inbound_secret"]
        if credentials["inbound_secret"].present?
          credentials["previous_inbound_secret"] = credentials["inbound_secret"]
          credentials["previous_rotated_at"] = Time.current.iso8601
        end
        credentials["inbound_secret"] = inbound_secret.strip
      end

      assign_attributes(
        feedback_exchange_config: FeedbackExchangeConfig.new(feedback_exchange_config.attributes.merge(settings.stringify_keys)),
        feedback_exchange_credentials: credentials.presence
      )
      save!
    end
  end

  # The HRIS API credentials, wrapped so no accessor can print a value.
  #
  # @return [HrisCredentials]
  def hris_secrets
    HrisCredentials.new(hris_credentials)
  end

  # Save the HRIS settings and credentials in one write. Unlisted settings keep
  # their value, and a blank credential keeps the stored one, so a form that
  # never echoes a secret can be saved without retyping it.
  #
  # The row is locked and reloaded first, so sync state the sync job wrote since
  # this tenant was loaded (`last_synced_at`, mapping edits) is kept, not
  # overwritten. A save that changes the account the sync reads (provider,
  # service user or token) voids a pending leavings confirmation and clears
  # the hold, as {#disconnect_hris!} does, so a run in flight writes no more
  # confirmed leavings, and drops the upcoming leaving dates the old account
  # sent and the parents its syncs read ({Hris::LevelMirror}), so the new
  # account's first reading moves no unit. Turning the sync on or off clears
  # the hold too, so a sync turned back on never shows an old one. Each of those saves moves
  # +hris_settings_generation+ on, so a run that began before it records no
  # hold ({#hris_syncs_as?}), even once the same account is back on.
  #
  # @param settings [Hash] HrisConfig attributes to change
  # @param service_user_id [String, nil]
  # @param api_token [String, nil]
  # @param webhook_secret [String, nil]
  # @raise [ActiveRecord::RecordInvalid] when the settings do not validate
  # @return [Boolean]
  def update_hris!(settings: {}, service_user_id: nil, api_token: nil, webhook_secret: nil)
    # A save that failed validation leaves its assignments behind, and a locked
    # reload refuses unsaved changes: start from what is stored.
    restore_attributes(%w[hris_config hris_credentials hris_settings_generation])
    with_lock do
      account = hris_account
      connection_was = hris_connection
      sync_was_enabled = hris_config.sync_enabled?
      credentials = (hris_credentials.is_a?(Hash) ? hris_credentials : {}).dup
      { "service_user_id" => service_user_id, "api_token" => api_token, "webhook_secret" => webhook_secret }
        .each do |key, value|
          value = value.to_s.strip
          credentials[key] = value if value.present?
        end

      assign_attributes(
        hris_config: HrisConfig.new(hris_config.attributes.merge(settings.stringify_keys)),
        hris_credentials: credentials.presence
      )
      self.hris_settings_generation += 1 if hris_account != account || hris_config.sync_enabled? != sync_was_enabled
      keep_replaced_legacy_digest(connection_was) if hris_account == account
      save!
      ActsAsTenant.with_tenant(self) do
        if hris_account != account
          HrisSyncIssue.clear_held_by_hris
          Hris::LevelMirror.forget_every_parent_reading
          drop_upcoming_leavings_from(account.first)
        elsif hris_config.sync_enabled? != sync_was_enabled
          HrisSyncIssue.clear_leavings_held
        end
        if hris_account == account
          HrisLeavingsConfirmation.restamp_pending!(from: connection_was.legacy_digest, to: hris_connection.digest)
          restamp_upcoming_leavings(account.first, from: connection_was.legacy_digest) if connection_was.legacy_digest != hris_connection.legacy_digest
        end
      end
    end
    claim_hris_facts_after_save
    true
  end

  # Hands the HRIS the person facts it supplies by default
  # ({OrgGraph::StructureAggregate::HRIS_FACTS}), once it is configured. A
  # fact whose provider was ever chosen keeps it, so this is safe to repeat;
  # disconnecting hands nothing back, as that is a handover.
  #
  # @return [Array<String>] the facts claimed
  def claim_hris_facts!
    return [] unless hris_config.configured?(self)

    ActsAsTenant.with_tenant(self) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).claim_facts(OrgGraph::StructureAggregate::HRIS_FACTS, hris_config.provider,
                                                        effective_on: today)
    end
  end

  # Sever the HRIS connection: credentials gone, sync off, and the upcoming
  # leaving dates the HRIS sent and the parents its syncs read dropped. The
  # config — provider, role mappings, level column — is months of accumulated
  # work and is kept intact for a reconnect.
  #
  # Severing must not be blockable by a config that no longer validates (the
  # case where disconnecting matters most), so this writes columns directly.
  #
  # @return [Boolean]
  def disconnect_hris!
    restore_attributes(%w[hris_config hris_credentials hris_settings_generation])
    with_lock do
      update_columns(
        hris_config: HrisConfig.new(hris_config.attributes.merge("sync_enabled" => false)),
        hris_credentials: nil,
        hris_settings_generation: hris_settings_generation + 1,
        updated_at: Time.current
      )
      ActsAsTenant.with_tenant(self) do
        HrisSyncIssue.clear_held_by_hris
        Hris::LevelMirror.forget_every_parent_reading
      end
      drop_upcoming_leavings_from(hris_config.provider)
    end
    true
  end

  # Remove the AI model's API key and switch suggestions off with it — the
  # legacy settings switch included — a model with no key can suggest
  # nothing, and {#update_ai_model!} refuses to switch suggestions back on
  # until a new key is saved. Writes columns directly, as {#disconnect_hris!}.
  #
  # @return [Boolean]
  def remove_ai_api_key!
    restore_attributes(%w[ai_config ai_credentials settings])
    with_lock do
      update_columns(
        ai_config: AiModelConfig.new(ai_config.attributes.merge("suggestions_enabled" => false)),
        ai_credentials: nil,
        settings: settings.to_h.except("evidence_suggestions_enabled", "evidence_suggestions_model"),
        updated_at: Time.current
      )
    end
    true
  end

  # Sever the feedback exchange: both signing secrets and their derived key
  # ids gone, exchange disabled. Peer, address, kinds and cursors are kept
  # for a reconnect — and the peer still holds its copies of the shared
  # secrets, which only it can discard. Writes columns directly, as
  # {#disconnect_hris!}; the key ids are cleared explicitly because the
  # before_validation sync does not run here.
  #
  # @return [Boolean]
  def disconnect_feedback_exchange!
    restore_attributes(%w[feedback_exchange_config feedback_exchange_credentials inbound_key_id previous_inbound_key_id])
    with_lock do
      update_columns(
        feedback_exchange_config: FeedbackExchangeConfig.new(feedback_exchange_config.attributes.merge("enabled" => false)),
        feedback_exchange_credentials: nil,
        inbound_key_id: nil,
        previous_inbound_key_id: nil,
        updated_at: Time.current
      )
    end
    true
  end

  # @return [Boolean] whether this tenant has a usable Slack connection
  def slack_connected?
    slack_bot_token.present?
  end

  # @return [String, nil] the Slack bot token, or nil when not connected
  def slack_bot_token
    slack_credentials.is_a?(Hash) ? slack_credentials["bot_token"].presence : nil
  end

  # @return [String, nil] the connected workspace's display name
  def slack_team_name
    slack_credentials.is_a?(Hash) ? slack_credentials["team_name"] : nil
  end

  # Record a completed Slack install. Persists the encrypted bot token and the
  # plain team id (used for inbound event routing later).
  #
  # @param bot_token [String]
  # @param team_id [String]
  # @param team_name [String, nil]
  # @param installed_by [String, nil] Person id of the installing admin
  # @return [Boolean]
  def connect_slack!(bot_token:, team_id:, team_name: nil, installed_by: nil)
    transaction do
      update!(
        slack_team_id: team_id,
        slack_credentials: { "bot_token" => bot_token, "team_name" => team_name, "installed_by" => installed_by }
      )
      # A reconnect may point at a different workspace, where the cached
      # per-user Slack ids no longer resolve — clear them so they re-resolve.
      tenant_users.where.not(slack_user_id: nil).update_all(slack_user_id: nil)
      # A reinstall hands back the same token, so nothing above may be dirty;
      # Slack::Identity reads the bump as "reconnected".
      touch
    end
    true
  end

  # Remove the Slack connection. Cached per-user Slack ids are cleared too so a
  # reconnect to a different workspace re-resolves identities.
  #
  # @return [void]
  def disconnect_slack!
    transaction do
      update!(slack_credentials: nil, slack_team_id: nil)
      tenant_users.where.not(slack_user_id: nil).update_all(slack_user_id: nil)
    end
  end

  # The tenant a request on this host should assume (#660), or nil.
  #
  # @param host [String, nil] `request.host`
  # @return [Tenant, nil]
  def self.for_host(host)
    domain = host.to_s.downcase.strip
    return nil if domain.blank?

    ActsAsTenant.without_tenant { find_by(custom_domain: domain) }
  end

  # The tenant the instance's own sign-in assumes (DEFAULT_TENANT_SLUG,
  # https://github.com/espaliahq/espalia/issues/12), or nil — also when the
  # slug names no tenant, so a typo degrades to instance sign-in, never a 500.
  #
  # @return [Tenant, nil]
  def self.default_sign_in_tenant
    slug = Rails.application.config.x.default_tenant_slug
    return nil if slug.blank?

    ActsAsTenant.without_tenant { find_by(slug: slug) }
  end

  # The hosts the instance itself answers on: the mailer/link host and the
  # OAuth issuer's. A tenant claiming one would pin the whole instance's
  # sign-in to itself. Best effort — a serving host configured nowhere
  # (an extra proxy alias) cannot be known here.
  #
  # @return [Array<String>]
  def self.instance_hosts
    hosts = [ Rails.application.config.action_mailer.default_url_options&.dig(:host) ]
    if (issuer = Rails.application.config.x.oauth_issuer).present?
      begin
        hosts << URI.parse(issuer).host
      rescue URI::InvalidURIError
        # a malformed issuer cannot name a host to protect
      end
    end
    hosts.compact.map(&:downcase).uniq
  end

  # Whether the HRIS sync is still on, for the account +began+ read, with no
  # save since that turned it off or on or changed the account. Those saves
  # are the ones that clear a hold, so a run records one only while the hold
  # it would replace still stands.
  #
  # @param began [Tenant] this tenant as a sync read it when it began
  # @return [Boolean]
  def hris_syncs_as?(began)
    hris_config.sync_enabled? && hris_account_as?(began) && hris_settings_generation == began.hris_settings_generation
  end

  # Whether the HRIS account is still the one +began+ read, whether or not
  # the sync is on.
  #
  # @param began [Tenant] this tenant as a sync read it when it began
  # @return [Boolean]
  def hris_account_as?(began) = hris_account == began.hris_account

  # An HRIS account as the keyed digests a leavings confirmation or an
  # upcoming leaving date carries. +digest+ is the one recorded now.
  # +legacy_digest+ is the one releases before it recorded, which hashed the
  # API token too. +replaced+ holds the legacy digests of the account's
  # earlier tokens, so a token save never stops a record naming the account.
  HrisConnection = Data.define(:digest, :legacy_digest, :replaced) do
    # @param digest [String, nil]
    # @param legacy_digest [String, nil]
    # @param replaced [Array<String>]
    def initialize(digest:, legacy_digest:, replaced: []) = super

    # @return [Array<String>] every legacy digest that names this account
    def legacy_digests = [ legacy_digest, *replaced ].compact

    # @param stored [String, nil] a digest a confirmation or date carries
    # @return [Boolean] whether it names this account
    def names?(stored) = stored.present? && (stored == digest || legacy_digests.include?(stored))
  end

  # This tenant's HRIS account ({#hris_account}), for a confirmation or an
  # upcoming leaving date to carry and compare. Neither digest leaves the
  # server, and neither can yield the token.
  #
  # @param account_of [Tenant] whose account: this tenant as a sync read it
  #   when it began, which a dup carries without an id
  # @return [HrisConnection]
  def hris_connection(account_of: self)
    digest = hris_digest("hris-account", account_of.hris_account)
    HrisConnection.new(digest:, legacy_digest: hris_digest("hris-leavings-connection", account_of.legacy_hris_account),
                       replaced: Array(account_of.hris_config.replaced_legacy_digests.to_h[digest]))
  end

  # The HRIS account and sync switch as saved now.
  HrisSync = Data.define(:connection, :writes)

  # {#hris_connection} as saved now, read under the lock a settings save
  # takes, so a save still in flight is waited for.
  #
  # @return [HrisConnection]
  def saved_hris_connection = saved_hris_sync.connection

  # {#saved_hris_connection}, with whether the HRIS sync is on
  # ({HrisConfig#configured?}), from the same read of the saved row. Both
  # settings saves ({#update_hris!}, {#disconnect_hris!}) hold the row
  # FOR UPDATE, so this read waits for one in flight.
  #
  # @return [HrisSync]
  def saved_hris_sync
    saved = Tenant.where(id:).lock("FOR KEY SHARE").first
    HrisSync.new(connection: saved.hris_connection, writes: saved.hris_config.configured?(saved))
  end

  protected

  # A new API token for the same service user is the same account.
  #
  # @return [Array<String, nil>] what names the account the HRIS sync reads
  def hris_account = [ hris_config.provider, hris_credential("service_user_id") ]

  # @return [Array<String, nil>] the account as {#hris_connection}'s legacy digest names it
  def legacy_hris_account = [ *hris_account, hris_credential("api_token") ]

  private

  def hris_credential(key) = (hris_credentials.is_a?(Hash) ? hris_credentials : {})[key]

  def hris_digest(purpose, account)
    key = Rails.application.key_generator.generate_key(purpose)
    OpenSSL::HMAC.hexdigest("SHA256", key, [ id, *account ].map(&:to_s).join("\0"))
  end

  def keep_replaced_legacy_digest(connection_was)
    return if connection_was.legacy_digest == hris_connection.legacy_digest

    replaced = hris_config.replaced_legacy_digests.to_h
    self.hris_config = HrisConfig.new(hris_config.attributes.merge("replaced_legacy_digests" => replaced.merge(connection_was.digest => connection_was.legacy_digests)))
  end

  # The dates the old account sent, once the save commits; see
  # {OrgGraph::DropDisconnectedUpcomingLeavingsJob}.
  def restamp_upcoming_leavings(provider, from:)
    return if provider.blank? || from.blank?

    to = hris_connection.digest
    ActiveRecord.after_all_transactions_commit do
      OrgGraph::RestampUpcomingLeavingsJob.perform_later(self, provider, from, to) { |job| raise job.enqueue_error if job.enqueue_error }
    rescue *ApplicationJob::ENQUEUE_ERRORS => e
      Rails.error.report(e, handled: true, context: { tenant_id: id, job: OrgGraph::RestampUpcomingLeavingsJob.name })
    end
  end

  def drop_upcoming_leavings_from(provider)
    return if provider.blank?

    ActiveRecord.after_all_transactions_commit do
      OrgGraph::DropDisconnectedUpcomingLeavingsJob.perform_later(self, provider) { |job| raise job.enqueue_error if job.enqueue_error }
    rescue *ApplicationJob::ENQUEUE_ERRORS => e
      Rails.error.report(e, handled: true, context: { tenant_id: id, job: OrgGraph::DropDisconnectedUpcomingLeavingsJob.name })
    end
  end

  # The settings are saved by now, so a failed claim is reported rather than
  # raised; predeploy and the next save claim again.
  def claim_hris_facts_after_save
    claim_hris_facts!
  rescue => e
    Rails.error.report(e, handled: true, context: { tenant_id: id })
  end

  def recorded_settings(zone, config) = { "time_zone" => zone, "min_group_size" => config&.min_group_size.to_s }

  def record_setting_changes
    now = recorded_settings(time_zone, comparison_config)
    before = previously_new_record? ? {} : recorded_settings(time_zone_before_last_save, comparison_config_before_last_save)
    changed = now.reject { |setting, value| before[setting] == value }
    return if changed.empty?

    at = Time.current
    # Not through `setting_changes`: a rolled-back row left in its target is saved again with the tenant's next save.
    ActsAsTenant.with_tenant(self) { changed.each { |setting, value| TenantSettingChange.create!(tenant_id: id, setting:, value:, changed_at: at) } }
    setting_changes.reset
    @setting_history = nil
  end

  # @return [Hash{String => Array<TenantSettingChange>}] each setting's changes, oldest first
  def setting_history
    @setting_history ||= ActsAsTenant.with_tenant(self) { setting_changes.order(:changed_at, :id).to_a }.group_by(&:setting)
  end

  # The end of a day in the zone in force at its end. A change counts only if
  # made before the day ended in the zone it replaced, so a day over in that zone
  # never moves, and a day still open then ends no earlier than the change.
  def end_in_zone_then(date)
    first, *later = setting_history.fetch("time_zone", [])
    zone, changed_at = later.reduce([ known_zone(first&.value || time_zone), nil ]) do |(zone, changed_at), row|
      break [ zone, changed_at ] if row.changed_at > date.in_time_zone(zone).end_of_day
      [ known_zone(row.value), row.changed_at ]
    end
    [ date.in_time_zone(zone).end_of_day, changed_at ].compact.max
  end

  def known_zone(name) = self.class.time_zone_known?(name) ? name : "UTC"

  # Newest first: the zone in force at `to`, back to the one in force at `from`.
  def zones_during(from, to)
    first, *later = setting_history.fetch("time_zone", [])
    changes = later.take_while { |row| row.changed_at <= to }
    opened = changes.take_while { |row| row.changed_at <= from }.last&.value || first&.value || time_zone
    [ opened, *changes.select { |row| row.changed_at > from }.map(&:value) ].map { known_zone(it) }.reverse
  end

  # Checked only when the zone changes, so a zone stored before an upgrade
  # renamed it never blocks an unrelated save.
  def time_zone_is_known
    errors.add(:time_zone, "isn't a time zone we know; use an IANA name such as Australia/Sydney") unless self.class.time_zone_known?(time_zone)
  end

  def custom_domain_is_not_the_instance_host
    return if custom_domain.blank?

    errors.add(:custom_domain, "is this instance's own host") if Tenant.instance_hosts.include?(custom_domain)
  end

  # The key ids the verifier looks a tenant up by, derived from the stored secrets.
  def sync_feedback_exchange_key_ids
    secrets = feedback_exchange_secrets
    self.inbound_key_id = secrets.inbound_secret && FeedbackExchange::Signature.key_id(secrets.inbound_secret)
    self.previous_inbound_key_id = secrets.previous_inbound_secret &&
                                   FeedbackExchange::Signature.key_id(secrets.previous_inbound_secret)
  end

  # Each signing secret is long enough to be random, and the two differ: protocol §6
  # asks for one secret per direction.
  def feedback_exchange_secrets_are_strong
    secrets = feedback_exchange_secrets
    { "Outbound secret" => secrets.outbound_secret, "Inbound secret" => secrets.inbound_secret }.each do |label, value|
      next if value.nil? || value.length >= FEEDBACK_EXCHANGE_MIN_SECRET_LENGTH

      errors.add(:base, "#{label} must be at least #{FEEDBACK_EXCHANGE_MIN_SECRET_LENGTH} characters. " \
                        "Generate one with `openssl rand -hex 32`.")
    end
    return unless secrets.outbound_secret && secrets.outbound_secret == secrets.inbound_secret

    errors.add(:base, "The outbound and inbound secrets must differ: use one secret per direction.")
  end

  # An inbound secret identifies the tenant a request is for, so two tenants must
  # not share one, current or previous.
  def feedback_exchange_inbound_secret_is_ours
    ids = [ inbound_key_id, previous_inbound_key_id ].compact
    return if ids.empty?

    taken = Tenant.where.not(id: id).where("inbound_key_id IN (:ids) OR previous_inbound_key_id IN (:ids)", ids: ids)
    errors.add(:base, "That inbound secret is already in use by another workspace. Use a new random secret.") if taken.exists?
  end

  # @return [void]
  def strip_state_labels
    STATE_LABEL_ATTRIBUTES.each do |attribute|
      value = public_send(attribute)
      next unless value.is_a?(String) && value != value.strip

      public_send(:"#{attribute}=", value.strip)
    end
  end

  # @raise [ActiveRecord::RecordInvalid]
  def reject_unsafe_ai_model!(previous:, stored_key:, new_key:, on_legacy_key:)
    return unless ai_config.valid? # save! reports what is wrong with the settings first

    moved = [ previous.provider, previous.normalized_base_url ] != [ ai_config.provider, ai_config.normalized_base_url ]
    if stored_key && !new_key && moved
      errors.add(:base, "Enter the API key again. The stored one is only sent to the provider and address it was saved for.")
    elsif ai_config.suggestions_enabled? && !(new_key || stored_key)
      legacy = on_legacy_key ? " This workspace has been using the deployment's key, which the AI model card does not fall back to." : ""
      errors.add(:base, "Add an API key to switch suggestions on.#{legacy}")
    end
    raise ActiveRecord::RecordInvalid, self if errors.any?
  end
end
