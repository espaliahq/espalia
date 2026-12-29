# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"
require_relative "../../support/around_resets"

class Projections::ReplayerTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include AroundResets

  PER_STREAM = PersonDevelopment::Projections::CurrentAssessment

  setup do
    @tenant = create(:tenant)
    @framework_id = SecureRandom.uuid_v7
    @cycle_id = SecureRandom.uuid_v7
    @capability = SecureRandom.uuid_v7
    @people = Array.new(2) { SecureRandom.uuid_v7 }.sort
    @projection = PER_STREAM.new
    define_cycle(@cycle_id)
    @people.each { assess(it) }
  end

  should "name only registered projections as exceptions, each with a way to rebuild" do
    registered = Projections::Registry.classes.index_by { it::PROJECTION_NAME }

    Projections::Replayer::EXCEPTIONS.each do |name, how|
      klass = registered.fetch(name) { flunk "#{name} is not a registered projection" }
      assert %i[reset_stream! unbacked_streams reset_unbacked!].all? { klass.respond_to?(it) }, name if how == :per_stream
    end
  end

  should "read each stream's ids back from its name" do
    _, pattern = Projections::Replayer.stream_naming(PER_STREAM, @tenant)
    stream = EventStreamNaming.person_development_stream(@people.first, @framework_id, tenant: @tenant)

    assert_equal({ "person_id" => @people.first, "framework_id" => @framework_id }, pattern.match(stream).named_captures)
  end

  context "the default" do
    setup { @default = AssessmentCycles::Projections::CurrentState }

    should "leave the old rows when the replay fails partway" do
      before = snapshot_read_models(@default, @tenant)
      assert_equal 1, before[:cycles].size

      failing = ->(**) { raise "stopped mid-replay" }
      Projections::Replayer.stub(:replay, failing) do
        assert_raises(RuntimeError) { Projections::Replayer.rebuild(projection_class: @default, tenant: @tenant) }
      end

      assert_equal before, snapshot_read_models(@default, @tenant)
    end
  end

  context "a per-stream rebuild" do
    should "end where a live run ends, and where a tenant-wide replay does" do
      live = snapshot_read_models(PER_STREAM, @tenant)

      applied = Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant)

      assert_equal 6, applied
      assert_equal live, snapshot_read_models(PER_STREAM, @tenant)
      PER_STREAM.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: PER_STREAM, tenant: @tenant)
      assert_equal live, snapshot_read_models(PER_STREAM, @tenant)
    end

    should "delete rows no stream's events back, as a reset does" do
      other_cycle = SecureRandom.uuid_v7
      define_cycle(other_cycle, framework_id: SecureRandom.uuid_v7)
      unbacked = ActsAsTenant.with_tenant(@tenant) do
        [ create(:person_framework_assignment, tenant: @tenant),
          AssessmentCycleProgress.create!(tenant: @tenant, cycle_id: other_cycle, person_id: @people.first) ]
      end

      Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant)

      unbacked.each { |row| assert_not row.class.exists?(row.id), "#{row.class} no event backs" }
      assert_equal 2, ActsAsTenant.with_tenant(@tenant) { AssessmentCycleProgress.count }
    end

    should "leave each stream old or new, never empty, when one fails" do
      live = snapshot_read_models(PER_STREAM, @tenant)
      ActsAsTenant.with_tenant(@tenant) { AssessmentLevelRating.update_all(self_rated_frequency: "rarely") }
      stale = snapshot_read_models(PER_STREAM, @tenant)
      first, second = @people

      stopping = lambda do |name, args, reset|
        raise "stopped on the second stream" if name == :reset_stream! && args[:person_id] == second

        reset.call
      end
      around_resets(PER_STREAM, stopping) do
        assert_raises(RuntimeError) { Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant) }
      end

      after = snapshot_read_models(PER_STREAM, @tenant)
      assert_equal rating_of(live, first), rating_of(after, first), "the first stream is new"
      assert_equal rating_of(stale, second), rating_of(after, second), "the second stream is old"
    end

    should "rebuild nothing more once a stream stays locked" do
      ActsAsTenant.with_tenant(@tenant) { AssessmentLevelRating.update_all(self_rated_frequency: "rarely") }
      stale = snapshot_read_models(PER_STREAM, @tenant)
      second = EventStreamNaming.person_development_stream(@people.second, @framework_id, tenant: @tenant)
      other = connect_elsewhere
      other.exec("SELECT pg_advisory_lock_shared(#{ProjectionVersion.stream_lock_key(second)})")

      error = ProjectionVersion.stub(:stream_wait, 0.2.seconds) do
        assert_raises(ProjectionVersion::LockUnavailable) do
          Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant)
        end
      end

      assert_match PER_STREAM::PROJECTION_NAME, error.message
      assert_equal rating_of(stale, @people.second), rating_of(snapshot_read_models(PER_STREAM, @tenant), @people.second)
    ensure
      other&.close
    end
  end

  context "a write to an assessment" do
    setup { @person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) } }

    should "share its stream's lock" do
      taken = []
      sharing = ->(stream, **, &block) { taken << stream && block.call }

      ProjectionVersion.stub(:writing_stream, sharing) { assign(@person) }

      assert_equal [ EventStreamNaming.person_development_stream(@person.id, @framework_id, tenant: @tenant) ], taken.uniq
    end

    should "refuse at once, writing nothing, while a rebuild holds its stream" do
      stream = EventStreamNaming.person_development_stream(@person.id, @framework_id, tenant: @tenant)

      refused, seconds = holding(ProjectionVersion.stream_lock_key(stream)) { assert_raises(ProjectionVersion::Rebuilding) { assign(@person) } }

      assert_equal "This assessment is being rebuilt; try again in a minute.", refused.message
      assert_operator seconds, :<, 1
      assert_empty Rails.configuration.event_store.read.stream(stream).to_a
    end

    should "refuse while a global replay holds its tenant, and pass for another tenant" do
      prefix = EventStreamNaming.org_structure_stream(tenant: @tenant)[ProjectionVersion::TENANT_PREFIX]
      other_tenant = create(:tenant)
      elsewhere = ActsAsTenant.with_tenant(other_tenant) { create(:person, tenant: other_tenant) }

      holding(ProjectionVersion.tenant_streams_lock_key(prefix)) do
        assert_raises(ProjectionVersion::Rebuilding) { assign(@person) }
        assert_nothing_raised { assign(elsewhere, tenant: other_tenant) }
      end
    end
  end

  context "a write to a framework" do
    should "share its stream's lock" do
      taken = []
      sharing = ->(stream, **, &block) { taken << stream && block.call }
      framework_id = SecureRandom.uuid_v7

      ProjectionVersion.stub(:writing_stream, sharing) do
        ActsAsTenant.with_tenant(@tenant) { Frameworks::CommandHandler.new.create_framework(framework_id, "Engineering") }
      end

      assert_equal [ EventStreamNaming.framework_stream(framework_id, tenant: @tenant) ], taken.uniq
    end

    should "refuse at once, writing nothing, while a rebuild holds its stream" do
      framework_id = SecureRandom.uuid_v7
      stream = EventStreamNaming.framework_stream(framework_id, tenant: @tenant)

      refused, seconds = holding(ProjectionVersion.stream_lock_key(stream)) do
        assert_raises(ProjectionVersion::Rebuilding) do
          ActsAsTenant.with_tenant(@tenant) { Frameworks::CommandHandler.new.create_framework(framework_id, "Engineering") }
        end
      end

      assert_equal "This framework is being rebuilt; try again in a minute.", refused.message
      assert_operator seconds, :<, 1
      assert_empty Rails.configuration.event_store.read.stream(stream).to_a
    end
  end

  context "the sweep after a per-stream rebuild" do
    should "keep every backed row" do
      before = snapshot_read_models(PER_STREAM, @tenant)

      Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant)

      assert_equal before, snapshot_read_models(PER_STREAM, @tenant)
      assert_equal 2, ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.count }
    end

    should "keep a row written with its event after the streams were listed" do
      latecomer = SecureRandom.uuid_v7
      arriving = lambda do |name, args, reset|
        reset.call.tap { assess(latecomer) if name == :reset_stream! && args[:person_id] == @people.last }
      end

      around_resets(PER_STREAM, arriving) { Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant) }

      assert ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.exists?(person_id: latecomer) }
    end

    should "leave another tenant's rows alone" do
      other_tenant = create(:tenant)
      theirs = ActsAsTenant.with_tenant(other_tenant) { create(:person_framework_assignment, tenant: other_tenant) }

      Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant)

      assert PersonFrameworkAssignment.unscoped.exists?(theirs.id)
    end
  end

  should "refuse a per-stream rebuild, resetting nothing, while a handled event sits outside its streams" do
    stray = PersonDevelopment::Events::SelfRated.new(
      data: { cycle_id: @cycle_id, capability_stable_id: @capability, level_ordinal: 3, frequency: "consistent", source: "human" },
      metadata: { tenant_id: @tenant.id }
    )
    Rails.configuration.event_store.append(stray, stream_name: "#{EventStreamNaming.org_structure_stream(tenant: @tenant)}-elsewhere")
    marker = ActsAsTenant.with_tenant(@tenant) { create(:person_framework_assignment, tenant: @tenant) }

    error = assert_raises(ArgumentError) { Projections::Replayer.rebuild(projection_class: PER_STREAM, tenant: @tenant) }

    assert_match "1 #{PER_STREAM::PROJECTION_NAME} events", error.message
    assert PersonFrameworkAssignment.unscoped.exists?(marker.id)
  end

  private

  def define_cycle(cycle_id, framework_id: @framework_id)
    append(AssessmentCycles::Events::CycleDefined, EventStreamNaming.assessment_cycle_stream(cycle_id, tenant: @tenant),
      cycle_id:, framework_id:, framework_version: 1, name: "Q1", cycle_type: "regular", defined_by: nil)
  end

  def assess(person_id)
    stream = EventStreamNaming.person_development_stream(person_id, @framework_id, tenant: @tenant)
    metadata = { person_id:, framework_id: @framework_id }
    append(PersonDevelopment::Events::PersonAssignedToFramework, stream, metadata:,
      person_id:, framework_id: @framework_id, role_id: SecureRandom.uuid_v7, level_id: SecureRandom.uuid_v7)
    append(PersonDevelopment::Events::JoinedAssessmentCycle, stream, metadata:, cycle_id: @cycle_id, framework_version: 1)
    append(PersonDevelopment::Events::SelfRated, stream, metadata:,
      cycle_id: @cycle_id, capability_stable_id: @capability, level_ordinal: 2, frequency: "consistent", source: "human")
  end

  def append(event_class, stream, metadata: {}, **data)
    event = event_class.new(data:, metadata: metadata.merge(tenant_id: @tenant.id))
    Rails.configuration.event_store.append(event, stream_name: stream)
    projection = event_class.name.start_with?("PersonDevelopment") ? @projection : AssessmentCycles::Projections::CurrentState.new
    projection.call(event)
  end

  def assign(person, tenant: @tenant)
    ActsAsTenant.with_tenant(tenant) do
      PersonDevelopment::CommandHandler.new.assign_to_framework(person.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
    end
  end

  # Holds +key+ exclusively on another connection, as a rebuild does, and
  # answers the block's value with how long it took.
  def holding(key)
    other = connect_elsewhere
    other.exec("SELECT pg_advisory_lock(#{key})")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    [ yield, Process.clock_gettime(Process::CLOCK_MONOTONIC) - started ]
  ensure
    other&.close
  end

  def rating_of(snapshot, person_id)
    snapshot[:assessment_level_ratings].select { it["person_id"] == person_id }.tap { assert_not_empty it }
  end

  def connect_elsewhere
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                 host: config[:host], port: config[:port] }.compact)
  end

  context "the event store a replay reads" do
    setup do
      @default = Rails.configuration.event_store
      @outer = RubyEventStore::Client.new(repository: RubyEventStore::InMemoryRepository.new)
      @inner = RubyEventStore::Client.new(repository: RubyEventStore::InMemoryRepository.new)
    end

    should "be the replay's store during the replay, and the app's after it" do
      seen = nil
      Projections::Replayer.with_replay_mode(event_store: @outer) { seen = Projections::Replayer.event_store }

      assert_same @outer, seen
      assert_same @default, Projections::Replayer.event_store
    end

    should "come back to the outer replay's store when a nested replay ends" do
      seen = []
      Projections::Replayer.with_replay_mode(event_store: @outer) do
        Projections::Replayer.with_replay_mode(event_store: @inner) { seen << Projections::Replayer.event_store }
        seen << Projections::Replayer.event_store
      end

      assert_equal [ @inner, @outer ], seen
      assert_same @default, Projections::Replayer.event_store
    end

    should "come back to the outer replay's store, still in replay mode, when a nested replay fails" do
      seen = nil
      Projections::Replayer.with_replay_mode(event_store: @outer) do
        assert_raises(RuntimeError) { Projections::Replayer.with_replay_mode(event_store: @inner) { raise "failed" } }
        seen = [ Projections::Replayer.event_store, Projections::Replayer.replay_mode? ]
      end

      assert_equal [ @outer, true ], seen
      assert_same @default, Projections::Replayer.event_store
      assert_not Projections::Replayer.replay_mode?
    end

    should "hand an own reset the store without replay mode, and give back the outer store when it fails" do
      seen = nil
      Projections::Replayer.with_replay_mode(event_store: @outer) do
        assert_raises(RuntimeError) do
          Projections::Replayer.with_event_store(@inner) do
            seen = [ Projections::Replayer.event_store, Thread.current[Projections::Replayer::REPLAY_MODE_KEY] ]
            raise "failed"
          end
        end
        seen << Projections::Replayer.event_store
      end

      assert_equal [ @inner, true, @outer ], seen
      assert_same @default, Projections::Replayer.event_store
    end
  end
end
