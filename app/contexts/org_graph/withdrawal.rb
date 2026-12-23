# frozen_string_literal: true

# The rule History, the membership fold and the structure aggregate share: a change back dated on its
# change's own day withdraws that change, and every change back traced to it, as if none had been made.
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
end
