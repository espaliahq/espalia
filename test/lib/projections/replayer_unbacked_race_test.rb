# frozen_string_literal: true

require "test_helper"
require_relative "../../support/two_connection_race"

# The write and the sweep run on two connections, so the test commits what
# they read and purges it after.
class Projections::ReplayerUnbackedRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  PROJECTION = PersonDevelopment::Projections::CurrentAssessment

  setup do
    @tenant = create(:tenant)
    @framework_id = SecureRandom.uuid_v7
    @person = create(:person, tenant: @tenant)
    @orphan = ActsAsTenant.with_tenant(@tenant) do
      create(:person_framework_assignment, tenant: @tenant, person_id: @person.id, framework_id: @framework_id)
    end
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "keep a row that a write backs while the sweep waits on it" do
    @writers_unconfirmed = true
    written, release = Queue.new, Queue.new
    rebuild = nil
    writer = in_thread do
      PersonDevelopment::CommandHandler.new.assign_to_framework(@person.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      written << backend_pid
      release.pop
    end
    writer_pid = written.pop(timeout: 15) or flunk("the write never finished: #{writer.join(1)&.value.inspect}")

    stream = EventStreamNaming.person_development_stream(@person.id, @framework_id, tenant: @tenant)
    tried = Queue.new
    lock = ProjectionVersion.method(:lock_stream_for_rebuild!)
    spy = ->(name, **options) { tried << name if name == stream; lock.call(name, **options) }
    sweep = ProjectionVersion.stub(:lock_stream_for_rebuild!, spy) do
      rebuild = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { Projections::Replayer.rebuild(projection_class: PROJECTION, tenant: @tenant) }
        :rebuilt
      rescue StandardError => e
        e
      end
      wait_for_sweep(rebuild, tried, behind: writer_pid)
      release << true
      rebuild.join(30) ? rebuild.value : flunk("the rebuild never finished")
    end

    assert_equal :committed, writer.join(15)&.value
    assert_equal :rebuilt, sweep
    assert PersonFrameworkAssignment.unscoped.exists?(@orphan.id), "the row the write backs survives the sweep"
  ensure
    release&.<< true
    @writers_unconfirmed = false if [ writer, rebuild ].compact.map { stopped?(it) }.all?
  end

  private

  def wait_for_sweep(rebuild, tried, behind:)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      return unless tried.empty?
      flunk "the rebuild ended before it reached the stream: #{rebuild.value.inspect}" unless rebuild.alive?
      blockers = ActiveRecord::Base.uncached { ActiveRecord::Base.connection.select_values("SELECT pg_blocking_pids(pid)::text FROM pg_stat_activity") }
      return if blockers.any? { it.delete("{}").split(",").map(&:to_i).include?(behind) }

      sleep 0.05
    end
    flunk "the sweep never reached the stream the write holds"
  end
end
