# frozen_string_literal: true

require "test_helper"
require "rake"

# A deploy rebuild that fails part-way keeps the tenants it finished on their
# new rows and leaves the stamp behind, so the retry predeploy runs rebuilds
# every tenant again instead of skipping a projection left half built.
class ProjectionsRebuildRetryTaskTest < ActiveSupport::TestCase
  PROJECTION = PersonDevelopment::Projections::CurrentAssessment
  TASKS = %w[events:projections:rebuild_if_stale events:projections:rebuild].freeze

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    TASKS.each { |t| Rake::Task[t].reenable }

    @tenants = Array.new(2) { create(:tenant) }
    # Rows no event backs: a tenant's rebuild wipes its row and replays
    # nothing back, so a surviving row marks a tenant not yet rebuilt.
    @markers = @tenants.to_h do |tenant|
      [ tenant, ActsAsTenant.with_tenant(tenant) { create(:person_framework_assignment, tenant:) } ]
    end
    ProjectionVersion.upsert(
      { name: PROJECTION::PROJECTION_NAME, version: PROJECTION::CODE_VERSION - 1, applied_at: 1.day.ago },
      unique_by: :name
    )
  end

  def rebuild_if_stale
    capture_io { Rake::Task["events:projections:rebuild_if_stale"].invoke(PROJECTION::PROJECTION_NAME) }
  ensure
    TASKS.each { |t| Rake::Task[t].reenable }
  end

  def rebuilt?(tenant)
    ActsAsTenant.with_tenant(tenant) { !PersonFrameworkAssignment.exists?(@markers[tenant].id) }
  end

  def stamped_version = ProjectionVersion.find(PROJECTION::PROJECTION_NAME).version

  should "rebuild every tenant again when a retry follows a rebuild that failed after some tenants committed" do
    rebuild = Projections::Replayer.method(:rebuild)
    seen = []
    failing = lambda do |**args|
      seen << args[:tenant]
      raise "replay failed" if @tenants.include?(args[:tenant]) && (seen & @tenants).size == 2

      rebuild.call(**args)
    end

    Projections::Replayer.stub(:rebuild, failing) do
      assert_raises(RuntimeError) { rebuild_if_stale }
    end

    first, second = seen & @tenants
    assert rebuilt?(first), "the tenant that finished keeps its new rows"
    assert_not rebuilt?(second), "the failed tenant keeps its old rows"
    assert_equal PROJECTION::CODE_VERSION - 1, stamped_version, "a failed rebuild doesn't move the stamp"

    retried = []
    recording = ->(**args) { retried << args[:tenant] && rebuild.call(**args) }
    Projections::Replayer.stub(:rebuild, recording) { rebuild_if_stale }

    assert_equal @tenants.sort_by(&:id), (retried & @tenants).sort_by(&:id), "the retry rebuilds every tenant"
    assert @tenants.all? { |tenant| rebuilt?(tenant) }
    assert_equal PROJECTION::CODE_VERSION, stamped_version
  end
end
