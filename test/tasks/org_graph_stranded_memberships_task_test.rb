# frozen_string_literal: true

require "test_helper"
require "rake"
require_relative "../support/stranded_membership"

class OrgGraphStrandedMembershipsTaskTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include StrandedMembership

  TASK = "org_graph:stranded_memberships"

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task[TASK].reenable
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    without_the_retire_handler do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(@org[:platform], effective_on: "2026-06-30")
      end
    end
  end

  teardown { ENV.delete("APPLY") }

  should "count each tenant's stranded memberships and change nothing on a dry run" do
    out = assert_no_difference(-> { Rails.configuration.event_store.read.count }) { run_task }

    assert_includes out, "[#{@tenant.id}] 2 stranded"
  end

  should "close them with APPLY=1, as the system, then find none" do
    ENV["APPLY"] = "1"

    assert_includes run_task, "[#{@tenant.id}] 2 stranded: 2 ended, 0 moved, 0 already closed, 0 failed, 0 left open, 0 without a retirement record"
    ended = Rails.configuration.event_store.read.of_type([ OrgGraph::Events::MembershipEnded ]).to_a.last(2)
    assert(ended.all? { it.metadata[:acting_via] == "system" })
    assert_includes run_task, "[#{@tenant.id}] 0 stranded"
  end

  should "report a tenant whose count fails, then carry on with the next" do
    broken, later = @tenant, create(:tenant)
    counting = OrgGraph::StrandedMemberships.instance_method(:count)
    OrgGraph::StrandedMemberships.define_method(:count) { @tenant == broken ? raise("boom") : counting.bind_call(self) }

    out = run_task

    assert_includes out, "[#{broken.id}] failed: RuntimeError"
    assert_includes out, "[#{later.id}] 0 stranded"
  ensure
    OrgGraph::StrandedMemberships.define_method(:count, counting)
  end

  should "name no one" do
    ENV["APPLY"] = "1"
    out = run_task

    %i[ada brook].each do |name|
      person = @org[name]
      [ person.id, person.name, person.email ].each { assert_not_includes out, it }
    end
  end

  private

  def run_task
    out, = capture_io { Rake::Task[TASK].invoke }
    Rake::Task[TASK].reenable
    out
  end
end
