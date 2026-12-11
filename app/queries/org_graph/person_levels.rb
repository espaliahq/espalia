# frozen_string_literal: true

# Each person's level as a number, read the way the Org Graph feed reads it:
# the level fact in effect on the feed's day, from whichever provider supplies it.
# A person with no level fact has no level. While the history projection is
# being rebuilt nobody has a level, and {#rebuilding?} says so, rather than
# show a level the feed wouldn't use.
#
#   levels = OrgGraph::PersonLevels.new(people)
#   levels[ada.id] # => 3, or nil when the label isn't a number
class OrgGraph::PersonLevels
  LEVEL = "level"

  # @param people [Enumerable<Person>]
  # @param tenant [Tenant]
  def initialize(people, tenant: ActsAsTenant.current_tenant)
    @people = people.to_a
    @tenant = tenant
  end

  # Runs the block while the history projection can't start a rebuild, so
  # levels read inside it stay readable to the end.
  #
  # @param tenant [Tenant]
  # @raise [ProjectionVersion::Rebuilding] when the history projection is being rebuilt
  # @return [Object] the block's result
  def self.while_readable(_tenant, &)
    ProjectionVersion.unless_rebuilding(OrgGraph::Projections::History::PROJECTION_NAME, &)
  end

  # @param person_id [String]
  # @return [Integer, nil]
  def [](person_id) = ordinals[person_id]

  # @return [Boolean] whether the levels are missing because the history
  #   projection is being rebuilt
  def rebuilding?
    ordinals
    @rebuilding
  end

  private

  def ordinals
    @ordinals ||= from_facts
  end

  def from_facts
    labels = ProjectionVersion.unless_rebuilding(OrgGraph::Projections::History::PROJECTION_NAME) { current_labels }
    @rebuilding = false
    @people.to_h { [ it.id, OrgGraph::LevelLabel.ordinal(labels[it.id]) ] }
  rescue ProjectionVersion::Rebuilding
    @rebuilding = true
    {}
  end

  def current_labels
    return {} if @people.empty?

    OrgFactPeriod.current.in_effect_on(OrgGraph::PersonAggregate.fact_day)
      .where(subject_type: OrgGraph::Projections::History::PERSON, subject_id: @people.map(&:id), fact: LEVEL)
      .pluck(:subject_id, Arel.sql("value->>'level'")).to_h
  end
end
