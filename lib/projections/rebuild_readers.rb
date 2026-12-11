# frozen_string_literal: true

# Which projections a rebuild would replay without an event a write stores
# while it runs. A rebuild resets and replays in one transaction from the
# events it read when it began, so a write it never saw is lost from those
# tables. {Projections::GuardedRepository} refuses the write instead.
#
# Derived from each projection's `handled_events`, so a projection that
# starts reading an event is guarded with no change here.
module Projections::RebuildReaders
  # A projection here rebuilds under the lock its writes take, and ends with
  # every write that raced it. `test/lib/projections/rebuild_guard_test.rb`
  # races a write against each one, and fails for a name it doesn't race.
  EXEMPT = {
    "account_grants/account_flags" => "Its reset writes the end state, holding the tenant's grants stream lock.",
    "tenant_settings/retention" => "Its reset writes the end state, holding the tenant's settings stream lock.",
    "tenant_planning_inputs/tables" => "Its reset writes the end state, holding the tenant's planning inputs stream lock.",
    "org_graph/people_columns" => "Its reset writes each person's end state, holding that person's stream lock.",
    "person_development/current_assessment" => "It rebuilds one stream at a time, holding that stream's lock.",
    "frameworks/published_state" => "It rebuilds one stream at a time, holding that stream's lock."
  }.freeze

  # @param events [Enumerable<RubyEventStore::Event>]
  # @return [Array<String>] the `PROJECTION_NAME`s that read any of them, sorted
  def self.for(events)
    of(events.map(&:class))
  end

  # @param event_classes [Enumerable<Class>]
  # @return [Array<String>] the `PROJECTION_NAME`s that read any of those types, sorted
  def self.of(event_classes)
    event_classes.flat_map { by_event.fetch(it, []) }.uniq.sort
  end

  # @return [Hash{Class => Array<String>}]
  def self.by_event
    @by_event ||= Projections::Registry.classes.reject { EXEMPT.key?(it::PROJECTION_NAME) }
                                       .each_with_object({}) do |projection, map|
      projection.handled_events.each { (map[it] ||= []) << projection::PROJECTION_NAME }
    end.freeze
  end
end
