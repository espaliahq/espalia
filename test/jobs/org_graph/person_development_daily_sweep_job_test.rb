# frozen_string_literal: true

require "test_helper"
require "fugit"

class OrgGraph::PersonDevelopmentDailySweepJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @tenant = create(:tenant, person_development_fed_at: Time.current)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @development = PersonDevelopment::CommandHandler.new
    as_tenant do
      @framework = create(:framework_state)
      role = create(:framework_role, code: "E", name: "Software Engineer")
      level = create(:framework_level, role_id: role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
      @lead, @next, @ada = Array.new(3) { create(:person, tenant: @tenant, hris_source: nil) }
      [ @lead, @next ].each { @people.record_person(it.id, **espalia(Date.current), employment_status: "employed") }
      @people.record_person(@ada.id, **espalia(Date.current), employment_status: "employed", manager_id: @lead.id)
      @development.assign_to_framework(@ada.id, @framework.framework_id, role.role_id, level.level_id)
      @development.record_reporting_manager(@ada.id, @framework.framework_id, @lead.id, source: "org_graph")
      @people.change_manager(@ada.id, @next.id, **espalia(Date.current + 10))
    end
  end

  should "record a manager change on its date in a tenant with no HRIS" do
    assert_equal({ @tenant.id => {} }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
    assert_equal @lead.id, manager_id

    travel_to(Date.current + 10) do
      assert_equal({ @tenant.id => { record_manager: 1 } }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
      assert_equal({ @tenant.id => {} }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
    end
    assert_equal @next.id, manager_id
  end

  should "leave a tenant that is not fed alone" do
    @tenant.update!(person_development_fed_at: nil)

    travel_to(Date.current + 10) { assert_empty OrgGraph::PersonDevelopmentDailySweepJob.perform_now }
    assert_equal @lead.id, manager_id
  end

  should "skip a tenant while its cut-over runs, and catch up the next day" do
    cutover = PG.connect(ActiveRecord::Base.connection.raw_connection.conninfo_hash.slice(:host, :port, :user, :password, :dbname).compact)
    cutover.exec_params("SELECT pg_advisory_lock($1)", [ OrgGraph::PeopleCutover.lock_key(@tenant) ])

    travel_to(Date.current + 10) do
      assert_equal({ @tenant.id => :skipped_during_cutover }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
      assert_equal @lead.id, manager_id
      cutover.exec_params("SELECT pg_advisory_unlock($1)", [ OrgGraph::PeopleCutover.lock_key(@tenant) ])
      assert_equal({ @tenant.id => { record_manager: 1 } }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
    end
  ensure
    cutover&.close
  end

  should "try again to record each person whose recording gave up, in any tenant" do
    other = create(:tenant)
    stranded = ActsAsTenant.with_tenant(other) { create(:person, tenant: other) }
    ActsAsTenant.with_tenant(other) { HrisSyncIssue.record_unrecorded_person(person_id: stranded.id) }

    assert_enqueued_with(job: OrgGraph::RecordSignedInPersonJob, args: [ other, stranded.id ]) do
      OrgGraph::PersonDevelopmentDailySweepJob.perform_now
    end
  end

  should "sweep every tenant even when trying again to record someone fails" do
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.record_unrecorded_person(person_id: @ada.id) }

    OrgGraph::RecordSignedInPersonJob.stub(:perform_later, ->(*) { raise ActiveJob::EnqueueError, "queue down" }) do
      travel_to(Date.current + 10) do
        assert_equal({ @tenant.id => { record_manager: 1 } }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
      end
    end
  end

  should "run every day in production" do
    entry = YAML.load_file(Rails.root.join("config/recurring.yml")).dig("production", "org_graph_person_development_daily_sweep")

    assert_equal "OrgGraph::PersonDevelopmentDailySweepJob", entry["class"]
    assert_equal "23 0 * * *", Fugit.parse(entry["schedule"]).to_cron_s
  end

  private

  def espalia(on) = { provider: "espalia", effective_on: on.iso8601 }

  def manager_id = as_tenant { @development.load(@ada.id, @framework.framework_id).manager_id }

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
