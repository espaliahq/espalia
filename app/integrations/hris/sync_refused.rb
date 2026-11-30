# frozen_string_literal: true

# Raised when an HRIS sync runs for a tenant whose Person Development the
# Org Graph does not feed. Only the feed assigns, moves and offboards people,
# so such a sync would update their rows and leave their development behind.
# The message names the runbooks that cut the tenant over, in the order to
# follow them, and nothing about the tenant's people.
class Hris::SyncRefused < StandardError
  PEOPLE_RUNBOOK = "docs/runbooks/org-graph-people-cutover.md"
  PERSON_DEVELOPMENT_RUNBOOK = "docs/runbooks/org-graph-person-development-cutover.md"

  # @param tenant [Tenant]
  # @return [Hris::SyncRefused, nil] the refusal a sync would meet now
  def self.for(tenant)
    new(tenant) unless tenant.person_development_fed?
  end

  # @param tenant [Tenant]
  # @raise [Hris::SyncRefused] unless the tenant is fed
  def self.check!(tenant)
    refusal = self.for(tenant)
    raise refusal if refusal
  end

  # @return [Array<String>] the runbooks still to follow, in order
  attr_reader :runbooks

  # @param tenant [Tenant]
  def initialize(tenant)
    @runbooks = [ (PEOPLE_RUNBOOK unless tenant.org_graph_people_projected?), PERSON_DEVELOPMENT_RUNBOOK ].compact
    super("The HRIS sync is off until this organisation is cut over to the Org Graph. Follow #{runbooks.join(', then ')}.")
  end
end
