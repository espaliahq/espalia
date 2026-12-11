# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class OrgGraph::RecordSignedInPersonJobTest < ActiveJob::TestCase
  include RebuildLock

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
  end

  should "leave an issue naming the person when an hour of tries meets a rebuild, and clear it once they're recorded" do
    job = OrgGraph::RecordSignedInPersonJob.new(@tenant, @person.id)
    job.exception_executions = { [ ProjectionVersion::Rebuilding ].to_s => OrgGraph::RecordSignedInPersonJob::RETRY_ATTEMPTS - 1 }

    while_rebuilding(@tenant, OrgGraph::Projections::History) { job.perform_now }

    issue = ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.find_by!(kind: "unrecorded_person") }
    assert_equal @person.id, issue.person_id
    assert_empty stream

    OrgGraph::RecordSignedInPersonJob.perform_now(@tenant, @person.id)

    assert_kind_of OrgGraph::Events::PersonRecorded, stream.sole
    assert_not ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.exists?(kind: "unrecorded_person") }
  end

  should "retry while a rebuild refuses it" do
    while_rebuilding(@tenant, OrgGraph::Projections::History) do
      assert_enqueued_with(job: OrgGraph::RecordSignedInPersonJob) do
        OrgGraph::RecordSignedInPersonJob.perform_now(@tenant, @person.id)
      end
    end

    assert_empty stream
  end

  should "record nothing and close the issue once the tenant's people are handed back to the HRIS" do
    ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.record_unrecorded_person(person_id: @person.id) }
    # Only a test clears the flag; nothing in the app does.
    @tenant.update!(org_graph_people_projected_at: nil)

    OrgGraph::RecordSignedInPersonJob.perform_now(@tenant, @person.id)

    assert_empty stream
    assert_not ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.exists?(kind: "unrecorded_person") }
  end

  private

  def stream
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person.id, tenant: @tenant)).to_a
  end
end
