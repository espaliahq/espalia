# frozen_string_literal: true

# Counts the people of one tenant whose stream holds a retirement that capped
# an earlier period of a unit, that cap's change back while a return stood, a
# leaving that withdrew the return, then a correction of that leaving, where
# the unit's membership end is not the leaving the stream holds. Before #1170
# such a correction left the unit's end where it was. Reads only, and prints
# only the count.
#
#   bin/rails runner script/org_graph/changed_back_lift_count.rb TENANT_ID
module ChangedBackLiftCount
  # Notes each unit whose earlier period's cap is changed back while a return
  # holds that cap's mark, with how many status events came before it.
  module Watch
    # @return [Hash{String => Integer}] each unit noted, by the status events before its lift
    def changed_back_earlier_periods = @changed_back_earlier_periods ||= {}

    private

    def lift_capped(unit_id, cap_id, lifted_on, lifted)
      latest = @periods.fetch(unit_id, []).last&.fetch(:entered_by, nil)
      marked = @returns.zip(@return_ends).any? { |_pair, cleared| cleared[:capped]&.key?(cap_id) }
      changed_back_earlier_periods[unit_id] ||= @status_events.size if lifted && lifted[:entered_by] != latest && marked
      super
    end
  end

  # @param tenant [Tenant]
  # @return [Integer] how many of the tenant's people match
  def self.count(tenant)
    OrgGraph::PersonAggregate.prepend(Watch) unless OrgGraph::PersonAggregate <= Watch
    ActsAsTenant.with_tenant(tenant) do
      repository = OrgGraph::Repository.new
      Person.pluck(:id).count { |id| matches?(repository.load_person(id)) }
    end
  end

  # @param person [OrgGraph::PersonAggregate]
  # @return [Boolean]
  def self.matches?(person)
    return false unless person.left?

    statuses = person.instance_variable_get(:@status_events)
    ends = person.instance_variable_get(:@membership_ends)
    person.changed_back_earlier_periods.any? do |unit_id, before|
      corrected = statuses.drop(before).each_cons(2).any? { |was, now| [ was, now ].all?(OrgGraph::Events::PersonLeft) }
      corrected && ends[unit_id] && ends[unit_id] != person.left_on.to_date.iso8601
    end
  end
end

puts ChangedBackLiftCount.count(Tenant.find(ARGV.fetch(0))) if defined?(Rails::Command::RunnerCommand) && !defined?(Minitest)
