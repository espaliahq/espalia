# frozen_string_literal: true

require "test_helper"

# Rebuilds a projection one committed step at a time, as a rebuild writes it:
# its reset, then each event its replay applies. After every step it asks whom
# the tenant admits, and fails if anyone is admitted whom the end state refuses.
class Projections::RebuildAdmissionGuardTest < ActiveSupport::TestCase
  PROVENANCE = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  # Projections whose steps this test doesn't walk yet, with the change that adds them.
  PENDING = {
    "person_development/assessment_authority" => "the per-tenant replayer change",
    "org_graph/structure" => "the per-tenant replayer change",
    "org_graph/members" => "the per-tenant replayer change",
    "person_development/current_assessment" => "the per-tenant replayer change",
    "person_development/evidence_requests" => "the per-tenant replayer change",
    "assessment_cycles/current_state" => "the per-tenant replayer change",
    "assessment_cycles/calibration_sessions" => "the per-tenant replayer change",
    "frameworks/published_state" => "the per-tenant replayer change",
    "team_planning/plan_members" => "the per-tenant replayer change"
  }.freeze

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
  end

  context "org_graph/people_columns" do
    should "admit no one a rebuild ends by refusing, at any step" do
      ActsAsTenant.with_tenant(@tenant) do
        recorded_as_left, left, returned, staying = create_list(:person, 4, tenant: @tenant)
        [ recorded_as_left, left, returned, staying ].each { create(:tenant_user, tenant: @tenant, person: it) }
        @handler.record_person(recorded_as_left.id, **PROVENANCE, employment_status: "left")
        @handler.record_person(left.id, **PROVENANCE, employment_status: "employed")
        @handler.leave(left.id, provider: "espalia", effective_on: "2026-03-01")
        @handler.record_person(returned.id, **PROVENANCE, employment_status: "employed")
        @handler.leave(returned.id, provider: "espalia", effective_on: "2026-03-01")
        @handler.return_to_work(returned.id, provider: "espalia", effective_on: "2026-04-01")
        @handler.record_person(staying.id, **PROVENANCE, employment_status: "employed")
      end
      admitted_at_end = admitted

      steps = rebuild_one_step_at_a_time(OrgGraph::Projections::PeopleColumns)

      assert_equal 2, admitted_at_end[:people].size
      steps.each do |step, seen|
        assert_empty seen[:people] - admitted_at_end[:people], "#{step} admitted a person the rebuild ends by refusing"
        assert_empty seen[:accounts] - admitted_at_end[:accounts], "#{step} admitted an account the rebuild ends by refusing"
      end
      assert_equal admitted_at_end, steps.last.last
    end
  end

  should "name only registered projections as pending" do
    assert_empty PENDING.keys - Projections::Registry.names
  end

  PENDING.each do |name, change|
    context name do
      should("admit no one a rebuild ends by refusing, at any step") { skip "Pending: #{change}" }
    end
  end

  private

  def admitted
    ActsAsTenant.with_tenant(@tenant) do
      { people: Person.where(**Person::ADMITTED).pluck(:id).sort, accounts: TenantUser.admitted.pluck(:id).sort }
    end
  end

  def rebuild_one_step_at_a_time(projection_class)
    projection_class.reset!(tenant: @tenant)
    steps = [ [ "the reset", admitted ] ]
    projection = projection_class.new
    events = Rails.configuration.event_store.read.of_type(projection_class.handled_events).to_a
                  .select { it.metadata[:tenant_id] == @tenant.id }
    events.each do |event|
      Projections::Replayer.with_replay_mode { ActsAsTenant.with_tenant(@tenant) { projection.call(event) } }
      steps << [ "replaying #{event.event_type.demodulize}", admitted ]
    end
    steps
  end
end
