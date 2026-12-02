# frozen_string_literal: true

# Raised when an HRIS sync refuses to write, after rolling back everything it
# did. The message says why, in counts and column names, never a person, and
# names the runbook to follow.
class Hris::SyncRefused < StandardError
  FIRST_SYNC_RUNBOOK = "docs/runbooks/org-graph-people-cutover.md#when-the-first-hris-sync-refuses"

  # @param reason [String] why a cut-over refused
  # @return [Hris::SyncRefused]
  def self.first_sync(reason)
    new("The first HRIS sync wrote nothing, as cutting over to the Org Graph refused: #{reason}. " \
        "Follow #{FIRST_SYNC_RUNBOOK}.")
  end
end
