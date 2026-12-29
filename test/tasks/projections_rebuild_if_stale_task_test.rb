# frozen_string_literal: true

require "test_helper"
require "rake"

# The predeploy hook's rebuild (events:projections:rebuild_if_stale): a
# projection already stamped at its CODE_VERSION must be left alone — a
# rebuild truncates live tables while the previous release still serves —
# while a stale stamp still gets the full reset-and-replay.
class ProjectionsRebuildIfStaleTaskTest < ActiveSupport::TestCase
  PROJECTION = PersonDevelopment::Projections::CurrentAssessment
  UNKNOWN = "frameworks/not_in_this_release"
  TASKS = %w[events:projections:rebuild_if_stale events:projections:rebuild events:projections:verify].freeze

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    TASKS.each { |t| Rake::Task[t].reenable }

    @tenant = create(:tenant)
    # A read-model row no event backs: a real rebuild's reset! wipes it and
    # nothing replays it, so its survival tells the two paths apart.
    @marker = ActsAsTenant.with_tenant(@tenant) { create(:person_framework_assignment, tenant: @tenant) }
  end

  def run_task(name = PROJECTION::PROJECTION_NAME)
    out, err = capture_io { Rake::Task["events:projections:rebuild_if_stale"].invoke(name) }
    TASKS.each { |t| Rake::Task[t].reenable }
    out + err
  end

  def stale!
    ProjectionVersion.upsert(
      { name: PROJECTION::PROJECTION_NAME, version: PROJECTION::CODE_VERSION - 1, applied_at: 1.day.ago },
      unique_by: :name
    )
  end

  def marker_exists?
    ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.exists?(@marker.id) }
  end

  should "skip the rebuild when the projection is already at its CODE_VERSION" do
    ProjectionVersion.stamp!(PROJECTION)

    out = run_task

    assert_match(/already at CODE_VERSION #{PROJECTION::CODE_VERSION}/, out)
    assert marker_exists?, "live rows must not be truncated"
  end

  should "rebuild and restamp when the stamp is behind" do
    ProjectionVersion.upsert(
      { name: PROJECTION::PROJECTION_NAME, version: PROJECTION::CODE_VERSION - 1, applied_at: 1.day.ago },
      unique_by: :name
    )

    out = run_task

    assert_match(/rebuilding/, out)
    assert_not marker_exists?, "a real rebuild resets the table"
    assert_equal PROJECTION::CODE_VERSION, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version
  end

  should "leave a stamp that is ahead of this image's CODE_VERSION alone" do
    ProjectionVersion.promote!(PROJECTION::PROJECTION_NAME, PROJECTION::CODE_VERSION + 1)

    out = run_task

    assert_match(/ahead of this image/, out)
    assert marker_exists?, "no truncate"
    assert_equal PROJECTION::CODE_VERSION + 1, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version,
      "the promotion must survive"
  end

  should "fail loudly and leave the tables and stamp as they were when the lock stays held" do
    ProjectionVersion.upsert(
      { name: PROJECTION::PROJECTION_NAME, version: PROJECTION::CODE_VERSION - 1, applied_at: 1.day.ago },
      unique_by: :name
    )
    key = ProjectionVersion.lock_key(PROJECTION::PROJECTION_NAME)
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    other = PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                         host: config[:host], port: config[:port] }.compact)
    other.exec("SELECT pg_advisory_lock_shared(#{key})")

    error = ProjectionVersion.stub(:rebuild_wait, 0.2.seconds) do
      assert_raises(ProjectionVersion::LockUnavailable) { run_task }
    end

    assert_match PROJECTION::PROJECTION_NAME, error.message
    assert marker_exists?, "nothing was reset"
    assert_equal PROJECTION::CODE_VERSION - 1, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version,
      "the stamp did not advance"
  ensure
    other&.close
  end

  should "rebuild one projection at a time, never by the operator's global replay" do
    ProjectionVersion.where(name: PROJECTION::PROJECTION_NAME).delete_all
    rebuilt = []
    rebuild = Projections::Replayer.method(:rebuild)
    recording = ->(**args) { rebuilt << args[:projection_class] && rebuild.call(**args) }
    global = ->(**) { flunk "predeploy ran the global replay" }

    Projections::GlobalReplayer.stub(:replay_all, global) do
      Projections::Replayer.stub(:rebuild, recording) { run_task }
    end

    assert_equal [ PROJECTION ], rebuilt.uniq
    assert_no_match(/rebuild_all/, Rails.root.join("bin/render-predeploy").read)
  end

  should "rebuild a projection that was never stamped" do
    ProjectionVersion.where(name: PROJECTION::PROJECTION_NAME).delete_all

    out = run_task

    assert_match(/never rebuilt/, out)
    assert_not marker_exists?
  end
  should "warn and skip a name this release doesn't register, rebuilding and stamping nothing" do
    ProjectionVersion.stamp!(PROJECTION)
    before = ProjectionVersion.order(:name).pluck(:name, :version)

    out = run_task(UNKNOWN)

    assert_match(/Skipping #{UNKNOWN}: this release doesn't register it/, out)
    assert_match PROJECTION::PROJECTION_NAME, out, "the warning lists the registered names"
    assert marker_exists?, "nothing was reset"
    assert_equal before, ProjectionVersion.order(:name).pluck(:name, :version)
    assert_nil ProjectionVersion.find_by(name: UNKNOWN)
  end

  should "still rebuild a stale known name listed after an unknown one" do
    stale!

    out = run_task(UNKNOWN) + run_task

    assert_match(/Skipping #{UNKNOWN}/, out)
    assert_match(/rebuilding/, out)
    assert_not marker_exists?
    assert_equal PROJECTION::CODE_VERSION, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version
  end

  should "leave verify failing a stale projection when an unknown name was skipped" do
    Projections::Registry.classes.each { |klass| ProjectionVersion.stamp!(klass) }
    run_task(UNKNOWN)
    capture_io { Rake::Task["events:projections:verify"].invoke }
    Rake::Task["events:projections:verify"].reenable

    stale!
    run_task(UNKNOWN)

    _, err = capture_io { assert_raises(SystemExit) { Rake::Task["events:projections:verify"].invoke } }
    assert_match(/#{PROJECTION::PROJECTION_NAME}: code=#{PROJECTION::CODE_VERSION}/, err)
    assert_equal PROJECTION::CODE_VERSION - 1, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version
  end

  should "fail on a name this release doesn't register once the store has stamped it" do
    ProjectionVersion.promote!(UNKNOWN, 3)

    error = assert_raises(SystemExit) { run_task(UNKNOWN) }

    assert_not error.success?
    assert_equal 3, ProjectionVersion.find(UNKNOWN).version, "the stamp is left alone"
    assert marker_exists?
  end

  should "name the stamped projection, the rollback and the runbook when it fails" do
    ProjectionVersion.promote!(UNKNOWN, 3)

    _, err = capture_io do
      assert_raises(SystemExit) { Rake::Task["events:projections:rebuild_if_stale"].invoke(UNKNOWN) }
    end

    assert_match(/#{UNKNOWN} is stamped at version 3, but this release doesn't register it/, err)
    assert_match(/rollback/, err)
    assert_match(%r{projection-rebuild.md#a-name-the-release-doesnt-register}, err)
  end

  should "still skip a misspelled name beside a stamped unknown one" do
    ProjectionVersion.promote!(UNKNOWN, 3)

    out = run_task("frameworks/publishd_state")

    assert_match(%r{Skipping frameworks/publishd_state}, out)
    assert_raises(SystemExit) { run_task(UNKNOWN) }
  end
end

# Path B's stamp promotion: after an out-of-band rebuild on the shipped handler
# code, the stamp is moved to the version the bump PR will declare, so its
# predeploy verifies without a second rebuild.
class ProjectionsMarkRebuiltTaskTest < ActiveSupport::TestCase
  PROJECTION = PersonDevelopment::Projections::CurrentAssessment

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task["events:projections:mark_rebuilt"].reenable
  end

  def mark(*args)
    out, = capture_io { Rake::Task["events:projections:mark_rebuilt"].invoke(*args) }
    Rake::Task["events:projections:mark_rebuilt"].reenable
    out
  end

  should "stamp the current CODE_VERSION when no version is given" do
    mark(PROJECTION::PROJECTION_NAME)
    assert_equal PROJECTION::CODE_VERSION, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version
  end

  should "promote the stamp to an explicit later version" do
    ProjectionVersion.stamp!(PROJECTION)
    target = PROJECTION::CODE_VERSION + 1

    out = mark(PROJECTION::PROJECTION_NAME, target.to_s)

    assert_match(/version #{target}/, out)
    assert_equal target, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version
  end

  should "reject a negative version" do
    assert_raises(SystemExit) { mark(PROJECTION::PROJECTION_NAME, "-1") }
    assert_nil ProjectionVersion.find_by(name: PROJECTION::PROJECTION_NAME)
  end

  should "refuse to move a stamp backwards" do
    ProjectionVersion.stamp!(PROJECTION)

    assert_raises(SystemExit) { mark(PROJECTION::PROJECTION_NAME, (PROJECTION::CODE_VERSION - 1).to_s) }
    assert_equal PROJECTION::CODE_VERSION, ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version
  end
end
