# frozen_string_literal: true

# What the viewer may change in one person's drawer (#132), resolved from
# {OrgGraphPolicy} so the view only reads flags. The commands check again.
#
# A membership an HRIS supplies stays with the HRIS; one added by hand can be
# moved and ended here. Only someone active can join a team, since the Units
# view shows active people only. A forgotten person has nothing left to change.
# Someone whose employment status Espalia holds can be marked as left, or back,
# by an admin or editor other than themselves, and only by an admin when their
# leaving ends an admin's access. A hire who left before starting can't be
# marked back ([#700](https://github.com/espaliahq/espalia/issues/700)). The same viewers can correct the
# start date, and the return of someone back at work
# ([#1035](https://github.com/espaliahq/espalia/issues/1035)).
class OrgGraphPolicy::PersonRights
  # @param policy [OrgGraphPolicy]
  # @param person [Person]
  # @param overview [OrgGraph::UnitsOverview] the live units, for choices
  # @param memberships [Array<OrgMembership>] the person's memberships of live units
  def initialize(policy, person, overview, memberships)
    @policy = policy
    @person = person
    @overview = overview
    @memberships = memberships
  end

  # @param membership [OrgMembership]
  # @return [Boolean] whether the viewer may move or end it
  def membership?(membership)
    !@person.forgotten? && membership.provider == OrgGraph::StructureAggregate::ESPALIA &&
      @policy.edit_membership?(@person, membership.unit)
  end

  # @param membership [OrgMembership]
  # @return [Array<OrgUnit>] the units it may move to, in tree order
  def destinations(membership)
    return [] unless membership?(membership)

    open_units.select { |unit| @policy.move_membership?(@person, membership.unit, unit) }
  end

  # @return [Array<OrgUnit>] the units the viewer may add the person to, in tree order
  def join_choices
    return [] if @person.forgotten? || @person.status != "active"

    @join_choices ||= open_units.select { |unit| @policy.edit_membership?(@person, unit) }
  end

  # @return [Boolean]
  def join? = join_choices.any?

  # @return [Boolean] whether the viewer may mark the person as left, or as back
  def status?
    return @status if defined?(@status)

    @status = !@person.forgotten? && @policy.mark_status?(@person) && ActsAsTenant.current_tenant.org_graph_people_projected? &&
              !viewer? && espalia_holds_status? && (recorded? || recordable?) && !left_before_starting?
  end

  # Read from their stream, not `people.status`, which a people columns rebuild rewrites.
  #
  # @return [Boolean] whether the Org Graph holds them as left
  def left? = recorded? && aggregate.left?

  # @return [Date, nil] their leaving date, the earliest a return can take, while the Org Graph holds them as left
  def left_on = left? ? aggregate.left_on : nil

  # @return [Boolean] whether the viewer may correct their start date
  def start_date? = status? && recorded?

  # @return [Date, nil] the latest start the handler takes: the leaving they are away on, or the one their return followed
  def latest_start
    if left?
      left_on unless aggregate.left_before_held_start?
    elsif recorded? && aggregate.since_return?
      aggregate.return_followed
    end
  end

  # @return [Date, nil] the start date the Org Graph holds
  def started_on = recorded? ? aggregate.started_on : nil

  # @return [Boolean] whether the viewer may move the return they are back at work on
  def return? = status? && recorded? && aggregate.since_return?

  # @return [Date, nil] the return they are back at work on
  def returned_on = (aggregate.returned_on if return?)

  # @return [Date, nil] the leaving that return followed, the earliest a correction can take
  def return_followed = (aggregate.return_followed if return?)

  # @return [Boolean] whether they are a hire yet to start, who may have a start after today
  def pending? = recorded? && aggregate.pending?

  private

  def viewer?
    context = @policy.context
    @person.id == context.person&.id || @person.reaches_login?(context.user)
  end

  # A hire who left before starting is recorded again as a hire, not returned.
  def left_before_starting? = left? && aggregate.left_before_starting?

  def aggregate = @aggregate ||= OrgGraph::Repository.new.load_person(@person.id)

  def recorded?
    return @recorded if defined?(@recorded)

    @recorded = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person.id)).limit(1).to_a.any?
  end

  # Whom a marking records first: someone who left before the Org Graph held
  # them has no leaving here to change, and an HRIS's next sync records the
  # people it carries.
  def recordable? = @person.status == "active" && @person.external_id.blank?

  def espalia_holds_status?
    kind = OrgGraph::PersonAggregate::FACT_KINDS.fetch(:employment_status)
    source = @person.hris_source if @person.external_id
    OrgGraph::CommandHandler.holder(kind, source:, providers: OrgGraph::Repository.new.fact_providers) ==
      OrgGraph::StructureAggregate::ESPALIA
  end

  def open_units
    @open_units ||= begin
      held = @memberships.to_set(&:unit_id)
      @overview.in_tree_order.reject { |unit| held.include?(unit.id) }
    end
  end
end
