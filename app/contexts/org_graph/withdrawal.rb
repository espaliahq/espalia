# frozen_string_literal: true

# The rule History, the membership fold, the structure aggregate, the Structure projection and the change back handler share:
# a change back dated on its change's own day withdraws that change, and every change back traced to it, as if none had been made.
module OrgGraph::Withdrawal
  # @param on [Date, String, nil] the change back's day
  # @param original_on [Date, String, nil] the day of the change it reverses
  # @return [Boolean]
  def self.withdraws?(on, original_on) = original_on.present? && on.to_s == original_on.to_s

  # Whether `event_id` is the withdrawn change or a change back traced to it.
  #
  # @param event_id [String, nil]
  # @param to [String] the withdrawn change's event id
  # @yieldparam id [String] an event id
  # @yieldreturn [String, nil] the id of the change that event reverses
  # @return [Boolean]
  def self.traced?(event_id, to:)
    seen = []
    while event_id && seen.exclude?(event_id)
      return true if event_id == to

      seen << event_id
      event_id = yield(event_id)
    end
    false
  end

  # Which changes stand withdrawn. Each change back on its change's own day withdraws the changes traced to that
  # change so far, itself included; newest first, a withdrawal counts unless a later one that counts withdrew it.
  #
  # @param log [Array<Array(String, String, String)>] each change's id, day and changed-back id, oldest first
  # @param keep [Array<String>] ids no withdrawal takes, so a change back still to be written finds them standing
  # @param itself [Boolean] whether a withdrawal takes itself, as History does; the membership fold keeps each
  #   one that counts and folds it where it differs from the terms left in effect on its day
  # @return [Set<String>]
  def self.withdrawn(log, keep: [], itself: true)
    reverses = log.to_h { |id, on, changed_back_id| [ id, [ on, changed_back_id ] ] }
    withdrawals = log.each_with_index.filter_map do |(id, on, changed_back_id), index|
      next unless reverses.key?(changed_back_id) && withdraws?(on, reverses.dig(changed_back_id, 0))

      [ id, log.first(itself ? index + 1 : index).map(&:first).select { |other| traced?(other, to: changed_back_id) { reverses.dig(it, 1) } } - keep ]
    end
    withdrawals.reverse.each_with_object(Set.new) { |(id, traced), withdrawn| withdrawn.merge(traced) unless withdrawn.include?(id) }
  end
end
