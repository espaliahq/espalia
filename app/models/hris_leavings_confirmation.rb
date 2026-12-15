# frozen_string_literal: true

# An admin's word that one held HRIS sync may mark its people as left
# ({Hris::BaseAdapter::ABSENCE_BRAKE}). It binds to the hold the admin saw:
# its row, provider, counts and a keyed digest of the people counted, so the
# same counts with one person swapped don't match.
#
# The next sync that reaches the brake settles it. If everything matches, the
# run records an attempt and lets its leavings through, and the confirmation is
# applied only once the run's last pass succeeds; a run that fails partway
# leaves it pending, with the attempt on the row. Anything else voids it. Rows
# are kept: they answer who let leavings through, and which run wrote them.
#
class HrisLeavingsConfirmation < ApplicationRecord
  acts_as_tenant :tenant

  belongs_to :tenant

  OUTCOMES = %w[pending applied voided].freeze

  validates :hold_id, :provider, :counts, :people_digest, :hold_first_seen_on,
            :confirmed_by_user_id, :confirmed_at, presence: true
  validates :outcome, inclusion: { in: OUTCOMES }

  scope :pending, -> { where(outcome: "pending") }

  OUTCOMES.each { |name| define_method(:"#{name}?") { outcome == name } }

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

  # The pending confirmation, if it answers exactly the hold a run reads.
  # Any other pending one is voided, keeping what the run read.
  #
  # @param hold_id [String] the leavings_held row the run sees
  # @param provider [String]
  # @param counts [Hash{String => Integer}] the run's {HrisSyncIssue::HELD_COUNTS}
  # @param people_digest [String]
  # @return [HrisLeavingsConfirmation, nil]
  def self.take_for(hold_id:, provider:, counts:, people_digest:)
    pending = self.pending.first or return
    return pending if pending.hold_id == hold_id && pending.provider == provider &&
                      pending.counts == counts && pending.people_digest == people_digest

    void_pending!(counts:)
    nil
  end

  # Voids the pending confirmation, if any.
  #
  # @param counts [Hash, nil] what the run that voided it read
  # @return [void]
  def self.void_pending!(counts: nil)
    now = Time.current
    pending.update_all(outcome: "voided", settled_at: now, settled_counts: counts, updated_at: now)
  end

  # Records, before any leaving is written, the run that sets out to apply it.
  # It commits on its own, so leavings a failing run wrote stay attributable.
  #
  # @param correlation_id [String]
  # @return [void]
  def record_attempt!(correlation_id:)
    attempt = { "correlation_id" => correlation_id, "at" => Time.current.iso8601(6) }
    self.class.pending.where(id:).update_all([ "attempts = attempts || ?::jsonb, updated_at = ?", [ attempt ].to_json, Time.current ])
    reload
  end

  # Marks it applied once its run has written every leaving, and clears the
  # hold. A confirmation voided meanwhile stays voided.
  #
  # @param correlation_id [String] the run's
  # @param counts [Hash{String => Integer}] what the run let through
  # @return [Boolean] whether it was applied
  def apply!(correlation_id:, counts:)
    transaction do
      lock!
      next false unless pending?

      update!(outcome: "applied", settled_at: Time.current, settled_counts: counts, settled_correlation_id: correlation_id)
      HrisSyncIssue.clear_leavings_held
      true
    end
  end
end
