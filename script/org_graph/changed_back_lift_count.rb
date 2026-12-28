# frozen_string_literal: true

# Counts the people of one tenant whose stream holds a retirement that capped
# an earlier period of a unit, a return, a leaving that withdrew it, that
# cap's change back on either side of that leaving, then a correction, where
# the unit's membership end is not the leaving the stream holds. It prints
# those who are left now, then on its own line those whose end stood apart at
# that correction and who have returned since. A one-time check: it reads
# only, and prints only the two counts.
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

  STATUS_CHANGES = [ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned, OrgGraph::Events::PersonJoined ].freeze

  # @param tenant [Tenant]
  # @return [Hash{Symbol => Integer}] the people who match and are left now, and
  #   those whose unit end stood apart at a correction and who have returned since
  def self.counts(tenant)
    OrgGraph::PersonAggregate.prepend(Watch) unless OrgGraph::PersonAggregate <= Watch
    ActsAsTenant.with_tenant(tenant) do
      Person.pluck(:id).each_with_object({ left: 0, returned: 0 }) do |id, counts|
        person, corrected, stale = fold(id)
        next unless corrected

        if person.left?
          counts[:left] += 1 if stale_end?(person, corrected)
        elsif stale
          counts[:returned] += 1
        end
      end
    end
  end

  # Folds one person's stream, judging the unit ends a leaving made while
  # already left wrote, once the next status change or the stream's end comes.
  #
  # @return [Array(OrgGraph::PersonAggregate, Integer, Boolean)] the person, the
  #   status events before the last such leaving, and whether an end stood
  #   apart at it
  def self.fold(person_id)
    person = OrgGraph::PersonAggregate.new
    was = corrected = stale = pending = nil
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person_id)).each do |event|
      now = STATUS_CHANGES.find { event.is_a?(it) }
      stale = stale_end?(person, corrected) if now && pending
      person.apply(event)
      next unless now

      pending = was == OrgGraph::Events::PersonLeft && now == was
      corrected = person.instance_variable_get(:@status_events).size - 1 if pending
      was = now
    end
    stale = stale_end?(person, corrected) if pending
    [ person, corrected, stale ]
  end

  # Whether a unit whose earlier period's cap was changed back before the
  # leaving at status event +corrected+ ends apart from the leaving's own end.
  def self.stale_end?(person, corrected)
    ends = person.instance_variable_get(:@membership_ends)
    periods = person.instance_variable_get(:@periods)
    person.changed_back_earlier_periods.any? do |unit_id, before|
      leaving_end = [ person.left_on.to_date.iso8601, periods.fetch(unit_id, []).last&.fetch(:changed_on, nil) ].compact.max
      before <= corrected && ends[unit_id] && ends[unit_id] != leaving_end
    end
  end
end

if defined?(Rails::Command::RunnerCommand) && !defined?(Minitest)
  counts = ChangedBackLiftCount.counts(Tenant.find(ARGV.fetch(0)))
  puts "left now: #{counts[:left]}"
  puts "returned since: #{counts[:returned]}"
end
