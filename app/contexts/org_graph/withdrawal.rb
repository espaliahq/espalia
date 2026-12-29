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
    position = log.each_with_index.with_object({}) { |((id), index), first| first[id] ||= index }
    backs = log.group_by(&:last).transform_values { it.map(&:first) }
    withdrawals = log.each_with_index.filter_map do |(id, on, changed_back_id), index|
      next unless reverses.key?(changed_back_id) && withdraws?(on, reverses.dig(changed_back_id, 0))

      [ id, traced_before(changed_back_id, itself ? index + 1 : index, position:, backs:) - keep ]
    end
    withdrawals.reverse.each_with_object(Set.new) { |(id, traced), withdrawn| withdrawn.merge(traced) unless withdrawn.include?(id) }
  end

  # Which changes History folds an owner or a membership again without: each withdrawn withdrawal and the change
  # backs traced to it. A withdrawal nobody withdrew stays, for the fold to step as any other change.
  #
  # @param log [Array<Array(String, String, String)>] each change's id, day and changed-back id, oldest first
  # @return [Set<String>]
  def self.withdrawn_withdrawals(log)
    reverses = log.to_h { |id, on, changed_back_id| [ id, [ on, changed_back_id ] ] }
    withdrawal = ->(id) { (back = reverses.dig(id, 1)) && reverses.key?(back) && withdraws?(reverses.dig(id, 0), reverses.dig(back, 0)) }
    ids = log.map(&:first)
    nested = ids.each_with_index.filter_map do |id, index|
      back = reverses.dig(id, 1)
      next unless withdrawal.(id) && withdrawal.(back)

      [ id, ids.first(index + 1).select { |other| traced?(other, to: back) { reverses.dig(it, 1) } } ]
    end
    nested.reverse.each_with_object(Set.new) { |(id, traced), taken| taken.merge(traced) unless taken.include?(id) }
  end

  # The change `root` and the change backs traced to it that come before `limit` in the log, walked down from
  # `root` so a long log costs only the chain.
  def self.traced_before(root, limit, position:, backs:)
    found = Set.new
    pending = [ root ]
    until pending.empty?
      id = pending.pop
      next if id.nil? || found.include?(id) || position.fetch(id, limit) >= limit

      found << id
      pending.concat(backs.fetch(id, []))
    end
    found.to_a
  end
  private_class_method :traced_before
end
