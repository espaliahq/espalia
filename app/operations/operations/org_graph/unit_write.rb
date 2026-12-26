# frozen_string_literal: true

# What the Org Graph's write tools share: the unit they act on, the day a
# change takes effect, and the command handlers, which check the policy for
# that unit and name who may make a change they refuse.
#
# Each write [#124](https://github.com/espaliahq/espalia/issues/124) takes
# effective_on, today by default, and runs the handlers as the caller. A unit
# or membership an HRIS supplies is refused, as on the web.
module Operations::OrgGraph::UnitWrite
  include Operations::OrgGraph::SourceSupport

  UUID_RE = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  def self.included(base)
    base.category :write
    base.parameter :effective_on, String, allow_blank: false
  end

  # The commands check {OrgGraphPolicy} against the unit itself. This keeps
  # out anyone who can't open the Units view, before any unit is looked up, so
  # a refusal tells them nothing about an id. Everyone who can change a unit
  # passes it.
  #
  # @raise [OrgGraph::Authorization::Refused] with one sentence for every write, which names no unit
  def policy_check
    authorize :org_graph, :show?
    return if Pundit.policy!(context, :org_graph).show_units?
    # An owner's units read unowned until a structure rebuild replays them, so
    # a refusal is asked again under the guard.
    return if structure_read { Pundit.policy!(context, :org_graph).show_units? }

    raise ::OrgGraph::Authorization::Refused, ::OrgGraph::Authorization::UNITS_REFUSAL
  end

  private

  # @return [String] ISO date, today unless the caller named one
  # @raise [Operations::Base::ParameterError]
  def effective_on
    return Tenant.today.iso8601 unless params[:effective_on]

    Date.iso8601(params[:effective_on]).iso8601
  rescue Date::Error
    raise Operations::Base::ParameterError, "effective_on must be a date like 2026-11-13, got #{params[:effective_on].inspect}"
  end

  # The commands refuse a change they can't keep with a message the caller
  # can act on, so it reaches them as a bad parameter.
  def refusing_as_parameter_errors(&) = refusals(&)

  # @param name [Symbol] the parameter that names the unit
  # @return [OrgUnit] a live unit
  # @raise [Operations::Base::ParameterError]
  def live_unit!(name)
    id = uuid!(name).downcase
    # A structure rebuild replays the units, so one can read missing or retired meanwhile.
    unit = structure_read { OrgUnit.find_by(id:) }
    raise Operations::Base::ParameterError, "#{name} names no unit in the Org Graph" unless unit
    raise Operations::Base::ParameterError, "#{unit.name} is retired" if unit.retired?

    unit
  end

  # Pass this to the command's own check, before anything reads the person,
  # so a refusal doesn't tell a known id from an unknown one.
  #
  # @param name [Symbol] the parameter that names the person
  # @return [String] the id, downcased
  # @raise [Operations::Base::ParameterError] unless it is a UUID
  def person_id!(name) = uuid!(name).downcase

  # @param name [Symbol] the parameter that names the person
  # @return [Person]
  # @raise [Operations::Base::ParameterError]
  def person!(name)
    Person.find_by(id: person_id!(name)) or
      raise Operations::Base::ParameterError, "#{name} names no person in this tenant"
  end

  def uuid!(name)
    value = params[name]
    return value if value.is_a?(String) && value.match?(UUID_RE)

    raise Operations::Base::ParameterError, "#{name} must be a UUID, got #{value.inspect}"
  end

  # Yields who supplies the person's membership of the unit, or nil, as their
  # stream has it: org_memberships is empty while a Members rebuild runs
  # ([#170](https://github.com/espaliahq/espalia/issues/170)).
  # Holds the stream's lock, so the command the block makes can't be overtaken,
  # after sharing the structure's, the order every person write takes them in.
  #
  # @param person [Person]
  # @param unit [OrgUnit]
  # @yieldparam provider [String, nil]
  def with_membership(person, unit)
    repository = ::OrgGraph::Repository.new
    ActiveRecord::Base.transaction do
      repository.lock_structure(shared: true)
      repository.lock_person(person.id)
      yield repository.load_person(person.id).membership_provider(unit.id)
    end
  end


  # @param unit [OrgUnit]
  # @raise [Operations::Base::ParameterError] if an HRIS mirrors the unit
  def held_by_espalia!(unit)
    return if unit.held_by_espalia?

    raise Operations::Base::ParameterError,
          "#{HrisConfig.provider_label(unit.provider)} supplies #{unit.name}; change it there"
  end

  # @param unit [OrgUnit]
  # @raise [Operations::Base::ParameterError] if the unit has live sub-units
  def without_live_children!(unit)
    children = unit.children.live.order(:name).pluck(:name)
    return if children.empty?

    raise Operations::Base::ParameterError,
          "Move or retire #{unit.name}'s sub-units first: #{children.to_sentence}"
  end

  # The memberships people can see: a leaver's row stays until its unit
  # retires, but no screen or read tool lists it.
  #
  # @param unit [OrgUnit]
  # @return [ActiveRecord::Relation<OrgMembership>]
  def active_memberships(unit) = unit.memberships.joins(:person).merge(Person.active)

  # @param cause_id [String, nil] shared by every event the handler writes
  def structure_handler(cause_id: nil) = ::OrgGraph::StructureCommandHandler.new(actor: context, cause_id: cause_id)

  def person_handler(cause_id: nil) = ::OrgGraph::CommandHandler.new(actor: context, cause_id: cause_id)

  # Uncached, and clearing what the request cached, so a read the request made during a rebuild doesn't answer here.
  def structure_read(&)
    ProjectionVersion.unless_rebuilding(::OrgGraph::Projections::Structure::PROJECTION_NAME) do
      ActiveRecord::Base.connection.clear_query_cache
      ActiveRecord::Base.uncached(&)
    end
  end
end
