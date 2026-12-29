# frozen_string_literal: true

# Counts, for each tenant, the retirements written before retirements named
# the withdrawal of their own structure, and how many of those a change back
# refuses because a withdrawal of that unit's structure came just before them.
# Tenants are numbered by creation order, so nothing that names one is
# printed. A one-time check: it reads only, and prints only the counts.
#
#   bin/rails runner script/org_graph/unnamed_withdrawal_retirement_count.rb
module UnnamedWithdrawalRetirementCount
  # @param tenant [Tenant]
  # @return [Hash{Symbol => Integer}] :unnamed retirements, and :refused among them
  def self.counts(tenant)
    events = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant:)).to_a
    unnamed = events.each_index.select do |index|
      events[index].is_a?(OrgGraph::Events::UnitRetired) && !events[index].data.key?(:withdrawal_id)
    end
    { unnamed: unnamed.size, refused: unnamed.count { withdrawn_just_before?(events, it) } }
  end

  # The same test as {OrgGraph::ChangeBackHandler#recorded_withdrawal}.
  def self.withdrawn_just_before?(events, index)
    previous = index.positive? && events[index - 1]
    previous.is_a?(OrgGraph::Events::TaxonomyDefined) && previous.data[:levels].empty? &&
      previous.data[:structure_unit_id] == events[index].data[:unit_id]
  end
end

if defined?(Rails::Command::RunnerCommand) && !defined?(Minitest)
  Tenant.order(:created_at, :id).each.with_index(1) do |tenant, number|
    counts = UnnamedWithdrawalRetirementCount.counts(tenant)
    puts "tenant #{number}: unnamed #{counts[:unnamed]}, refused #{counts[:refused]}"
  end
end
