# frozen_string_literal: true

# Whether the viewer may mark one person as left, or back, or correct their
# start or return, read from the person and their stream alone. The person
# drawer asks through {OrgGraphPolicy::PersonRights}; the leaving page asks
# directly, as it must open while a structure rebuild replays the units.
#
# Someone whose employment status Espalia holds can be marked as left, or back,
# by an admin or editor other than themselves, and only by an admin when their
# leaving ends an admin's access. A hire who left before starting can't be
# marked back ([#700](https://github.com/espaliahq/espalia/issues/700)). The same viewers can correct the
# start date, and the return of someone back at work
# ([#1035](https://github.com/espaliahq/espalia/issues/1035)).
class OrgGraphPolicy::StatusRights
  # @param policy [OrgGraphPolicy]
  # @param person [Person]
  def initialize(policy, person)
    @policy = policy
    @person = person
  end

  # @return [Boolean] whether the viewer may mark the person as left, or as back
  def status? = leaving? && !left_before_starting?

  # The leaving page stays open once a hire it marked as left before starting
  # can't be marked back, so it can show the leaving it recorded.
  #
  # @return [Boolean] whether the viewer may open the person's leaving page
  def leaving?
    return @leaving if defined?(@leaving)

    @leaving = !@person.forgotten? && @policy.mark_status?(@person) && ActsAsTenant.current_tenant.org_graph_people_projected? &&
               !viewer? && espalia_holds_status? && (recorded? || recordable?)
  end

  # Read from their stream, not `people.status`, which a people columns rebuild rewrites.
  #
  # @return [Boolean] whether the Org Graph holds them as left
  def left? = recorded? && aggregate.left?

  # @return [Date, nil] their leaving date, the earliest a return can take, while the Org Graph holds them as left
  def left_on = left? ? aggregate.left_on : nil

  # @return [Boolean] whether the viewer may correct their start date
  def start_date? = status? && recorded? && aggregate.start_correctable?

  # @return [Date, nil] the start date the Org Graph holds
  def started_on = recorded? ? aggregate.recorded_start : nil

  # @return [Boolean] whether the viewer may move the return they are back at work on
  def return? = status? && recorded? && aggregate.return_correctable?

  # @return [Date, nil] the return they are back at work on
  def returned_on = (aggregate.returned_on if return?)

  # @return [Date, nil] the leaving that return followed, the earliest a correction can take
  def return_followed = (aggregate.leaving_followed if return?)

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
end
