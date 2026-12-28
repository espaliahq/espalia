# frozen_string_literal: true

# Counts the people of one tenant whose stream holds a retirement that capped
# an earlier period of a unit, a return, a leaving that withdrew it, that
# cap's change back on either side of that leaving, then a correction, where
# the unit's membership end is not the leaving the stream holds. A one-time
# check: it reads only, and prints only the count.
#
#   bin/rails runner script/org_graph/changed_back_lift_count.rb TENANT_ID
module ChangedBackLiftCount
  # Notes each unit whose earlier period's cap is changed back while a return,
  # standing or withdrawn, that cleared the unit's end holds that cap's mark,
  # with how many status events came before it.
  module Watch
    # @return [Hash{String => Integer}] each unit noted, by the status events before its lift
    def changed_back_earlier_periods = @changed_back_earlier_periods ||= {}

    private

    def lift_capped(unit_id, cap_id, lifted_on, lifted)
      latest = @periods.fetch(unit_id, []).last&.fetch(:entered_by, nil)
      marked = [ *@return_ends, *@withdrawn.map { it[1] } ].any? { |cleared| cleared[:capped]&.key?(cap_id) && cleared[:ends].key?(unit_id) }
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

    ends = person.instance_variable_get(:@membership_ends)
    periods = person.instance_variable_get(:@periods)
    person.changed_back_earlier_periods.any? do |unit_id, before|
      leaving_end = [ person.left_on.to_date.iso8601, periods.fetch(unit_id, []).last&.fetch(:changed_on, nil) ].compact.max
      corrected?(person, before) && ends[unit_id] && ends[unit_id] != leaving_end
    end
  end

  # Whether a leaving made while already left comes after the lift.
  def self.corrected?(person, before)
    changes = person.instance_variable_get(:@status_events).each_with_index.select do |event, _|
      [ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned, OrgGraph::Events::PersonJoined ].any? { event.is_a?(it) }
    end
    changes.each_cons(2).any? { |(was, _), (now, at)| at >= before && [ was, now ].all?(OrgGraph::Events::PersonLeft) }
  end
end

puts ChangedBackLiftCount.count(Tenant.find(ARGV.fetch(0))) if defined?(Rails::Command::RunnerCommand) && !defined?(Minitest)
