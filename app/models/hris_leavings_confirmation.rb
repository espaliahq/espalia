# frozen_string_literal: true

# An admin's word that one held HRIS sync may mark its people as left
# ({Hris::BaseAdapter::ABSENCE_BRAKE}). It binds to the hold the admin saw:
# its row, provider, counts and a keyed digest of the people counted, so the
# same counts with one person swapped don't match. It binds to the HRIS account
# it was given under too ({Tenant#hris_connection}), so a sync under any other
# account voids it, even one a release from before this saved. A new API token
# for the same service user is the same account.
#
# The next sync that reaches the brake settles it. If the row, provider, people
# and leaving counts match ({#answers_run?}), the run records an attempt and
# lets its leavings through, and the confirmation is applied only once the
# run's last pass succeeds; a run that fails partway
# leaves it pending, with the attempt on the row. Anything else settles it:
# voided when no run set out to apply it, attempted when one did and didn't
# finish, so some or all of its leavings may have been written. A voided row
# says why ({VOID_REASONS}): the app voids one as its hold changes or
# clears, or as a sync reads too few leavings for the brake to hold and
# its ordinary rule decides them; an operator's console sweep marks its own. Rows are kept:
# they answer who let leavings through, and which run wrote them.
# Forgetting a person erases nothing here: confirmed_by_user_id stays, and a
# reader names a confirmer with no membership left {Person::FORMER_MEMBER},
# and a member with no person {AN_ADMIN}.
# A platform admin with no membership here keeps their id too, and reads as
# {PLATFORM_ADMIN}, so the tenant never sees a name or address it doesn't hold.
#
class HrisLeavingsConfirmation < ApplicationRecord
  acts_as_tenant :tenant

  belongs_to :tenant

  OUTCOMES = %w[pending applied attempted voided].freeze
  # Null on a row voided before reasons were recorded.
  VOID_REASONS = %w[hold_changed operator below_brake].freeze
  PLATFORM_ADMIN = "A platform admin"
  AN_ADMIN = "An admin"

  # Raised when a row is settled under another tenant than its own.
  class WrongTenant < StandardError; end

  validates :hold_id, :provider, :counts, :people_digest, :hold_first_seen_on,
            :confirmed_by_user_id, :confirmed_at, presence: true
  validates :outcome, inclusion: { in: OUTCOMES }
  validates :void_reason, inclusion: { in: VOID_REASONS }, allow_nil: true

  scope :pending, -> { where(outcome: "pending") }

  OUTCOMES.each { |name| define_method(:"#{name}?") { outcome == name } }

  # Whether a run finished letting it through but couldn't write every leaving.
  #
  # @return [Boolean]
  def fell_short? = attempted? && settled_correlation_id.present?

  # Whether this confirmation is of that hold: the same row, provider, people
  # and leaving counts. The employed total isn't compared, as in {#answers_run?},
  # so a hold recorded again by a run that brought someone back still shows it.
  #
  # @return [Boolean]
  def answers?(hold_id:, provider:, counts:, people_digest:)
    self.hold_id == hold_id && self.provider == provider &&
      self.class.leaving_counts(self.counts) == self.class.leaving_counts(counts) && self.people_digest == people_digest
  end

  # Whether a run may apply this confirmation: the same row, provider, people,
  # leaving counts and HRIS account. The employed total isn't compared, as a
  # returner the held run wrote raises it. Leaving it out can't widen what is
  # let through: a run lets through only the people its own lists still show
  # leaving, among those confirmed, and the people digest pins who they are.
  # One with no account digest, given before confirmations carried one,
  # answers no run.
  #
  # @return [Boolean]
  def answers_run?(hold_id:, provider:, counts:, people_digest:, connection:)
    self.hold_id == hold_id && self.provider == provider && self.people_digest == people_digest &&
      self.class.leaving_counts(self.counts) == self.class.leaving_counts(counts) && given_under?(connection)
  end

  # Whether it was given under this HRIS account.
  #
  # @param connection [Tenant::HrisConnection]
  # @return [Boolean]
  def given_under?(connection) = connection.names?(connection_digest)

  # @param hold [HrisSyncIssue]
  # @return [Boolean]
  def answers_hold?(hold)
    answers?(hold_id: hold.id, provider: hold.provider, counts: hold.counts, people_digest: hold.held_people_digest)
  end

  # Whether it answers this hold under the HRIS account as stored: the test
  # the HRIS page and the hold's message both read ({.pending_for},
  # {HrisSyncIssue#confirmation_pending?}). It reads the stored row, as a
  # refused save leaves what was typed on the tenant in memory.
  #
  # @param hold [HrisSyncIssue]
  # @return [Boolean]
  def stands_for?(hold) = answers_hold?(hold) && given_under?(Tenant.find(tenant_id).hris_connection)

  # A keyed digest of the people a hold counts. It names no one, and needs no
  # credential beyond the app's own key, so the brake never waits on one.
  #
  # @param tenant [Tenant]
  # @param provider [String]
  # @param person_ids [Array<String>]
  # @return [String]
  def self.people_digest(tenant, provider, person_ids)
    key = Rails.application.key_generator.generate_key("hris-leavings-held")
    OpenSSL::HMAC.hexdigest("SHA256", key, [ tenant.id, provider, *person_ids.map(&:to_s).sort ].join("\0"))
  end

  # The pending confirmation, if it answers the hold a run reads ({#answers_run?}).
  # Any other pending one is settled by {.void_pending!}, keeping what the run read,
  # unless the run is stale: one the settings it began with no longer drive
  # ({Tenant#hris_syncs_as?}) takes nothing and voids nothing.
  # It locks the row it reads, so call it inside the transaction that records
  # the run's attempt: a confirmation can't be voided between the two.
  #
  # @param hold_id [String] the leavings_held row the run sees
  # @param provider [String]
  # @param counts [Hash{String => Integer}] the run's {HrisSyncIssue::HELD_COUNTS}
  # @param people_digest [String]
  # @param connection [Tenant::HrisConnection] the account the run read
  # @param syncing_as [Tenant] the tenant as the run read it when it began
  # @return [HrisLeavingsConfirmation, nil]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.take_for(hold_id:, provider:, counts:, people_digest:, connection:, syncing_as:)
    pending = self.pending.where(tenant: Tenant.current!).lock.first or return
    # A plain read: a save locks the tenant before it voids this row, so a tenant lock here could deadlock.
    return unless Tenant.find(Tenant.current!.id).hris_syncs_as?(syncing_as)
    return pending if pending.answers_run?(hold_id:, provider:, counts:, people_digest:, connection:)

    void_pending!(counts: held_counts(counts))
    nil
  end

  # Records a confirmation of the hold under the HRIS account as it reads now,
  # or returns the pending one that already answers both. Any other pending one
  # is settled by {.void_pending!}. Call it inside the transaction that locked
  # the hold: a save that changes the account clears the hold first, so once
  # the hold is locked the account read here is the one it was recorded under.
  #
  # @param hold [HrisSyncIssue] the leavings_held row the admin read
  # @param user_id [String] the confirmer's
  # @param as_platform_admin [Boolean] whether they confirm with no membership here
  # @return [Array(HrisLeavingsConfirmation, Boolean)] the confirmation, and whether it is new
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.confirm!(hold, user_id:, as_platform_admin: false)
    tenant = Tenant.current!
    connection = Tenant.find(tenant.id).hris_connection
    pending = self.pending.where(tenant:).lock.first
    return [ pending, false ] if pending&.answers_hold?(hold) && pending.given_under?(connection)

    void_pending! if pending
    [ create!(hold_id: hold.id, provider: hold.provider, counts: held_counts(hold.counts), people_digest: hold.held_people_digest,
              connection_digest: connection.digest, hold_first_seen_on: hold.first_seen_on, confirmed_by_user_id: user_id,
              confirmed_as_platform_admin: as_platform_admin, confirmed_at: Time.current), true ]
  end

  # The four {HrisSyncIssue::HELD_COUNTS}, string-keyed: all a confirmation
  # compares, so a key either side carries besides them never voids one.
  #
  # @param counts [Hash]
  # @return [Hash{String => Integer}]
  def self.held_counts(counts) = counts.to_h.stringify_keys.slice(*HrisSyncIssue::HELD_COUNTS)

  # The held counts but the employed total: what a hold or run is matched on ({#answers?}, {#answers_run?}).
  #
  # @param counts [Hash]
  # @return [Hash{String => Integer}]
  def self.leaving_counts(counts) = held_counts(counts).except("employed")

  # Settles the pending confirmation, if any, that no run will apply: attempted
  # when a run set out to apply it, voided when none did, for `reason`.
  #
  # @param counts [Hash, nil] what the run that settled it read
  # @param reason [String] one of {VOID_REASONS}, kept only on a voided row
  # @return [void]
  # @raise [ArgumentError] for a reason outside {VOID_REASONS}
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.void_pending!(counts: nil, reason: "hold_changed")
    raise ArgumentError, "Unknown void reason #{reason.inspect}" unless VOID_REASONS.include?(reason)

    tenant = Tenant.current!
    now = Time.current
    outcome = Arel.sql("CASE WHEN jsonb_array_length(attempts) > 0 THEN 'attempted' ELSE 'voided' END")
    void_reason = Arel.sql("CASE WHEN jsonb_array_length(attempts) > 0 THEN NULL ELSE #{connection.quote(reason)} END")
    pending.where(tenant:).update_all(outcome:, void_reason:, settled_at: now, settled_counts: counts, updated_at: now)
  end

  # Moves the current tenant's pending confirmation from the digest releases
  # before {Tenant::HrisConnection} stored to the one stored now, so a new API
  # token for the same account, which changes the old digest, keeps it.
  #
  # @param from [String] the old digest under the token being replaced
  # @param to [String] the account's digest now
  # @return [void]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.restamp_pending!(from:, to:)
    pending.where(tenant: Tenant.current!, connection_digest: from).update_all(connection_digest: to, updated_at: Time.current)
  end

  # The current tenant's pending confirmation.
  #
  # @return [HrisLeavingsConfirmation, nil]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.pending_one = pending.find_by(tenant: Tenant.current!)

  # The current tenant's pending confirmation, only when it {#stands_for?} this hold.
  #
  # @param hold [HrisSyncIssue, nil] the leavings_held row
  # @return [HrisLeavingsConfirmation, nil]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.pending_for(hold)
    pending_one&.then { it if hold && it.stands_for?(hold) }
  end

  # The current tenant's latest confirmation that is no longer pending.
  #
  # @return [HrisLeavingsConfirmation, nil]
  # @raise [ActsAsTenant::Errors::NoTenantSet] outside a tenant
  def self.last_settled
    where(tenant: Tenant.current!).where.not(outcome: "pending").order(settled_at: :desc, id: :desc).first
  end

  # Who gave it, as a reader names them. A platform admin with no membership
  # is {PLATFORM_ADMIN}; a current member with no person is {AN_ADMIN}; a
  # confirmer with no membership left here, or one forgotten, is
  # {Person::FORMER_MEMBER}. All keep their id.
  #
  # @return [Hash{Symbol => String}] id and name
  # @raise [ActsAsTenant::Errors::NoTenantSet, WrongTenant]
  def confirmed_by
    ensure_current_tenant!
    return { id: confirmed_by_user_id, name: PLATFORM_ADMIN } if confirmed_as_platform_admin

    membership = TenantUser.find_by(tenant_id:, user_id: confirmed_by_user_id, forgotten_at: nil)
    { id: confirmed_by_user_id, name: confirmer_name(membership) }
  end

  # Records, before any leaving is written, the run that sets out to apply it.
  # It commits on its own, so leavings a failing run wrote stay attributable.
  #
  # @param correlation_id [String]
  # @return [Boolean] whether it recorded the attempt; false once the confirmation is settled
  # @raise [ActsAsTenant::Errors::NoTenantSet, WrongTenant]
  def record_attempt!(correlation_id:)
    ensure_current_tenant!
    attempt = { "correlation_id" => correlation_id, "at" => Time.current.iso8601(6) }
    recorded = self.class.pending.where(id:)
                   .update_all([ "attempts = attempts || ?::jsonb, updated_at = ?", [ attempt ].to_json, Time.current ]) == 1
    reload
    recorded
  end

  # Writes onto a run's own attempt entry the counts it wrote, when the row was
  # voided while the run was writing. Every leaving a run writes already counts
  # itself ({#record_leaving_written!}), so this writes only for a run voided
  # before it wrote any, recording zero. A retried job keeps its correlation id,
  # so a run can hold several entries; the counts go on its latest. It changes
  # neither the outcome nor any settled field, and writes nothing once that
  # entry holds counts, or when the row or the attempt is gone.
  #
  # @param correlation_id [String] the run's
  # @param counts [Hash{String => Integer}] what the run wrote
  # @return [Boolean] whether it wrote them
  # @raise [ActsAsTenant::Errors::NoTenantSet, WrongTenant]
  def record_written!(correlation_id:, counts:)
    write_attempt_counts(self.class.all, correlation_id:, counts:, unwritten_only: true)
  end

  # Writes onto a run's latest attempt entry the leavings it has written so
  # far, in the transaction that wrote the latest of them, so a run that stops
  # before it settles still leaves its count. Call it holding this row
  # FOR NO KEY UPDATE, as Hris::BaseAdapter#write_confirmed_leaving does.
  #
  # @param correlation_id [String] the run's
  # @param counts [Hash{String => Integer}] what the run has written
  # @return [Boolean] whether it wrote them; false once the row is settled
  # @raise [ActsAsTenant::Errors::NoTenantSet, WrongTenant]
  def record_leaving_written!(correlation_id:, counts:)
    write_attempt_counts(self.class.pending, correlation_id:, counts:, unwritten_only: false)
  end

  # Marks it applied once its run has written every leaving, and clears the
  # hold. A confirmation settled meanwhile stays as it was settled.
  #
  # @param correlation_id [String] the run's
  # @param counts [Hash{String => Integer}] what the run let through
  # @return [Boolean] whether it was applied
  # @raise [ActsAsTenant::Errors::NoTenantSet, WrongTenant]
  def apply!(correlation_id:, counts:)
    ensure_current_tenant!
    transaction do
      lock_hold
      lock!
      next false unless pending?

      update!(outcome: "applied", settled_at: Time.current, settled_counts: counts, settled_correlation_id: correlation_id)
      HrisSyncIssue.clear_leavings_held
      true
    end
  end

  # Marks it attempted when its run wrote fewer leavings than it let through,
  # with the counts it wrote. The hold stays for the next sync to weigh again,
  # and can't be confirmed until then ({HrisSyncIssue#shortfall_of}).
  #
  # @param correlation_id [String] the run's
  # @param counts [Hash{String => Integer}] what the run wrote
  # @return [Boolean] whether it was settled
  # @raise [ActsAsTenant::Errors::NoTenantSet, WrongTenant]
  def fall_short!(correlation_id:, counts:)
    ensure_current_tenant!
    transaction do
      hold = lock_hold
      lock!
      next false unless pending?

      update!(outcome: "attempted", settled_at: Time.current, settled_counts: counts, settled_correlation_id: correlation_id)
      hold&.stand_shortfall!(id)
      true
    end
  end

  private

  def confirmer_name(membership)
    return Person::FORMER_MEMBER unless membership

    person = membership.person
    return AN_ADMIN unless person

    person.forgotten? ? Person::FORMER_MEMBER : person.name
  end

  def write_attempt_counts(scope, correlation_id:, counts:, unwritten_only:)
    ensure_current_tenant!
    latest = <<~SQL.squish
      (SELECT max(i) FROM jsonb_array_elements(attempts) WITH ORDINALITY AS entries(a, i)
        WHERE a->>'correlation_id' = :correlation_id)
    SQL
    entry = <<~SQL.squish
      attempts = (SELECT jsonb_agg(CASE WHEN i = #{latest}
                                        THEN a || jsonb_build_object('written', CAST(:counts AS jsonb)) ELSE a END ORDER BY i)
                    FROM jsonb_array_elements(attempts) WITH ORDINALITY AS entries(a, i)),
      updated_at = :now
    SQL
    condition = "#{latest} IS NOT NULL"
    condition += " AND attempts -> (#{latest} - 1)::int -> 'written' IS NULL" if unwritten_only
    scope.where(id:).where(condition, correlation_id:)
         .update_all([ entry, { correlation_id:, counts: counts.to_json, now: Time.current } ]) == 1
  end

  # The hold first, then this row: the order a confirming admin takes them in,
  # so a confirmation and the sync settling one never wait on each other.
  def lock_hold = HrisSyncIssue.where(tenant_id:, kind: "leavings_held", id: hold_id).lock.first

  def ensure_current_tenant!
    raise WrongTenant, "confirmation #{id} belongs to another tenant" unless tenant_id == Tenant.current!.id
  end
end
