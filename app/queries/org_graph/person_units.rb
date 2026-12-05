# frozen_string_literal: true

# The names of the live units each person is in, from the Org Graph's
# members. A tenant the feed doesn't place people for yet shows the
# department its HRIS last sent, as does any tenant while the members or
# structure projection is being rebuilt.
#
#   units = OrgGraph::PersonUnits.new(people)
#   units[ada.id] # => ["Payments", "Platform"]
class OrgGraph::PersonUnits
  # @param people [Enumerable<Person>]
  # @param tenant [Tenant]
  def initialize(people, tenant: ActsAsTenant.current_tenant)
    @people = people.to_a
    @tenant = tenant
  end

  # @param person_id [String]
  # @return [Array<String>] one name per unit, by name, so two units that
  #   share a name both show; empty when they are in none
  def [](person_id) = names.fetch(person_id, [])

  # @return [Boolean] whether the names came from the members projection
  def from_org_graph?
    names
    @from_org_graph
  end

  private

  def names
    @names ||= @tenant&.person_development_fed? ? from_members : from_department
  end

  def from_department
    @from_org_graph = false
    @people.to_h { [ it.id, [ it.department.presence ].compact ] }
  end

  def from_members
    rows = ProjectionVersion.unless_rebuilding(OrgGraph::Projections::Members::PROJECTION_NAME,
                                               OrgGraph::Projections::Structure::PROJECTION_NAME) { member_rows }
    @from_org_graph = true
    rows.group_by(&:first).transform_values do |units|
      units.uniq { it[1] }.sort_by { it.values_at(2, 1) }.map(&:last)
    end
  rescue ProjectionVersion::Rebuilding
    from_department
  end

  def member_rows
    return [] if @people.empty?

    OrgMembership.in_live_units.where(person_id: @people.map(&:id)).pluck(:person_id, "org_units.id", "org_units.name")
  end
end
