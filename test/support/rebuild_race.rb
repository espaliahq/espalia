# frozen_string_literal: true

# Rebuilds a projection as Projections::Replayer.rebuild does, watching it
# from, or writing on, another connection. Include it in a test that commits
# (no transactional tests) and sets @tenant, and prepend {ObserveEachEvent}
# to each projection it watches, so a step runs after every event applied.
module RebuildRace
  STEP_KEY = :rebuild_race_after_step
  READ_TIMEOUT = 10
  RESETS = %i[reset! reset_stream! reset_unbacked!].freeze

  module ObserveEachEvent
    def call(event) = super.tap { Thread.current[STEP_KEY]&.call("applying #{event.event_type}") }
  end

  private

  def assert_unseen_mid_rebuild(projection_class)
    before = snapshot_read_models(projection_class, @tenant)
    assert before.values.any?(&:present?), "the setup gives #{projection_class::PROJECTION_NAME} rows to rebuild"

    steps = rebuild_watching(projection_class)

    assert_equal before, snapshot_read_models(projection_class, @tenant), "the rebuild ends with the rows it began with"
    assert_operator steps.size, :>, 1
    steps.each { |step, seen| assert_equal before, seen, "after #{step}, another connection saw rows the rebuild doesn't end with" }
  end

  def assert_write_lands_during_rebuild(projection_class, &write)
    before = snapshot_read_models(projection_class, @tenant)

    assert_equal :written, write_during_rebuild(projection_class, &write)
    landed = snapshot_read_models(projection_class, @tenant)
    assert_not_equal before, landed, "the write changes #{projection_class::PROJECTION_NAME}"
    rebuild(projection_class)
    assert_equal snapshot_read_models(projection_class, @tenant), landed, "a rebuild after the write ends where the race did"
  end

  def rebuild_watching(projection_class)
    steps = []
    Thread.current[STEP_KEY] = ->(step) { steps << [ step, read_elsewhere(projection_class) ] }
    rebuild(projection_class)
    steps
  ensure
    Thread.current[STEP_KEY] = nil
  end

  # Starts the write on another connection once the rebuild has reset, and
  # waits for it only once the rebuild ends, as a write may wait on its locks.
  #
  # @return [:written, ProjectionVersion::Rebuilding]
  def write_during_rebuild(projection_class, &write)
    writer = nil
    Thread.current[STEP_KEY] = lambda do |_step|
      writer ||= Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { ActsAsTenant.with_tenant(@tenant, &write) }
        :written
      rescue ProjectionVersion::Rebuilding => e
        e
      end
      writer.join(0.5)
    end
    rebuild(projection_class)
    writer.join(READ_TIMEOUT) or flunk("the write to #{projection_class::PROJECTION_NAME} never ended")
    writer.value
  ensure
    Thread.current[STEP_KEY] = nil
  end

  def rebuild(projection_class)
    ProjectionVersion.with_operation_lock(projection_class::PROJECTION_NAME, tenant: @tenant) do
      observing_resets(projection_class) { Projections::Replayer.rebuild(projection_class:, tenant: @tenant) }
    end
  end

  # Stubbed for the one rebuild, as other tests stub the same resets.
  def observing_resets(projection_class, &rebuild)
    RESETS.select { projection_class.respond_to?(it) }.reduce(rebuild) do |inner, name|
      reset = projection_class.method(name)
      observed = ->(*args, **kwargs) { reset.call(*args, **kwargs).tap { Thread.current[STEP_KEY]&.call(name.to_s) } }
      proc { projection_class.stub(name, observed, &inner) }
    end.call
  end

  def read_elsewhere(projection_class)
    reader = Thread.new { ActiveRecord::Base.connection_pool.with_connection { snapshot_read_models(projection_class, @tenant) } }
    reader.join(READ_TIMEOUT) or flunk("another connection's read of #{projection_class::PROJECTION_NAME} waited on the rebuild")
    reader.value
  end

  def assert_refused_for_plan(outcome)
    assert_kind_of ProjectionVersion::Rebuilding, outcome, "the write went ahead while the plan's tables rebuilt"
    assert_equal TeamPlanning::Repository::REBUILDING, outcome.message
  end

  def set_level(person, level)
    @planning.set_change(@plan_id, TeamPlanning::Events::LevelSet, scenario_id: @q1, subject_id: person.id, end_state: { level: })
  end

  def assess(person_id)
    current_assessment = PersonDevelopment::Projections::CurrentAssessment
    record_on_assessment(current_assessment, person_id, PersonDevelopment::Events::PersonAssignedToFramework,
      person_id:, framework_id: @framework_id, role_id: SecureRandom.uuid_v7, level_id: SecureRandom.uuid_v7)
    record_on_assessment(current_assessment, person_id, PersonDevelopment::Events::JoinedAssessmentCycle,
      cycle_id: @cycle_id, framework_version: 1)
    record_on_assessment(current_assessment, person_id, PersonDevelopment::Events::SelfRated,
      cycle_id: @cycle_id, capability_stable_id: @capability, level_ordinal: 2, frequency: "consistent", source: "human")
  end

  def record_on_assessment(projection_class, person_id, event_class, **data)
    stream = EventStreamNaming.person_development_stream(person_id, @framework_id, tenant: @tenant)
    record(projection_class, event_class, stream, metadata: { person_id:, framework_id: @framework_id }, **data)
  end

  def record(projection_class, event_class, stream, metadata: {}, **data)
    event = event_class.new(data:, metadata: metadata.merge(tenant_id: @tenant.id))
    Rails.configuration.event_store.append(event, stream_name: stream)
    projection_class.new.call(event)
  end

  def start_plan
    planner = create(:person, tenant: @tenant)
    user = create(:user)
    tenant_user = create(:tenant_user, tenant: @tenant, user:, person: planner, role: :admin)
    @planning = TeamPlanning::CommandHandler.new(actor: AuthorizationContext.new(user:, tenant_user:, person: planner))
    @plan_id = SecureRandom.uuid_v7
    @planning.create_plan(@plan_id, name: "Next year", base_on: "2027-01-01")
    planner
  end

  def fork_step(parent_id, name, ends_on: nil)
    SecureRandom.uuid_v7.tap { @planning.fork_scenario(@plan_id, it, parent_id:, relation: "then", name:, ends_on:) }
  end
end
