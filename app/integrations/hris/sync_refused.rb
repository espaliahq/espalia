# frozen_string_literal: true

# Raised when an HRIS sync refuses to write: a first sync whose cut-over
# refused, after rolling back everything it did, or a sync for a tenant whose
# people the Org Graph does not hold or whose Person Development it does not
# feed. Only the Org Graph writes a person's title, manager and status, and
# only the feed assigns, moves and offboards people, so such a sync would
# leave one or the other behind. The message says why in counts and column
# names, never a person, and names the runbooks to follow, in order.
class Hris::SyncRefused < StandardError
  PEOPLE_RUNBOOK = "docs/runbooks/org-graph-people-cutover.md"
  PERSON_DEVELOPMENT_RUNBOOK = "docs/runbooks/org-graph-person-development-cutover.md"
  FIRST_SYNC_RUNBOOK = "#{PEOPLE_RUNBOOK}#when-the-first-hris-sync-refuses".freeze
  # What the HRIS page tells a tenant's admins. The runbooks are for whoever
  # operates the installation, so they stay in the log and the MCP tool.
  NOTICE = "This workspace's people are not on the Org Graph yet, so the HRIS sync is off. " \
           "Whoever operates this Espalia installation must cut the organisation over to the Org Graph, " \
           "and the sync turns back on once they have."

  # @param reason [String] why a cut-over refused
  # @return [Hris::SyncRefused]
  def self.first_sync(reason)
    new("The first HRIS sync wrote nothing, as cutting over to the Org Graph refused: #{reason}. " \
        "Follow #{FIRST_SYNC_RUNBOOK}.", runbooks: [ FIRST_SYNC_RUNBOOK ])
  end

  # @param tenant [Tenant]
  # @return [Hris::SyncRefused, nil] the refusal a sync would meet now; a first sync cuts the tenant over instead
  def self.for(tenant)
    return if tenant.hris_first_sync?
    return if tenant.org_graph_people_projected? && tenant.person_development_fed?

    runbooks = [ (PEOPLE_RUNBOOK unless tenant.org_graph_people_projected?),
                 (PERSON_DEVELOPMENT_RUNBOOK unless tenant.person_development_fed?) ].compact
    new("The HRIS sync is off until this organisation is cut over to the Org Graph. Follow #{runbooks.join(', then ')}.", runbooks:)
  end

  # @param tenant [Tenant]
  # @raise [Hris::SyncRefused] unless the tenant's people are cut over and its Person Development fed
  def self.check!(tenant)
    refusal = self.for(tenant)
    raise refusal if refusal
  end

  # @return [Array<String>] the runbooks to follow, in order
  attr_reader :runbooks

  # @param message [String]
  # @param runbooks [Array<String>]
  def initialize(message, runbooks:)
    @runbooks = runbooks
    super(message)
  end
end
