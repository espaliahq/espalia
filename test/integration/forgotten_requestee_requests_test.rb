# frozen_string_literal: true

require "test_helper"

# Forgetting the person a pending request asked closes that request, on its
# own stream and in the table, and keeps what the requester wrote
# ([#764](https://github.com/espaliahq/espalia/issues/764)).
class ForgottenRequesteeRequestsTest < ActiveSupport::TestCase
  PROVENANCE = { provider: "espalia", effective_on: "2020-01-01" }.freeze

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, role: :admin)
      @assessee = create(:person, tenant: @tenant)
      @asked = create(:person, tenant: @tenant)
      @handler = PersonDevelopment::CommandHandler.new
      @framework_id = SecureRandom.uuid_v7
      @handler.assign_to_framework(@assessee.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      @request_id = SecureRandom.uuid_v7
      @handler.request_evidence(@assessee.id, @framework_id, @request_id, requested_by_id: @assessee.id,
        requestee_person_id: @asked.id, capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 3,
        message: "How did the launch go?")
    end
  end

  def forget_asked
    TenantSettings::CommandHandler.new(@tenant).enable_scheduled_forgetting { 1 }
    ActsAsTenant.with_tenant(@tenant) do
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.sync_person(@asked.id, **PROVENANCE, employment_status: "employed")
      handler.sync_person(@asked.id, **PROVENANCE, employment_status: "left", left_on: "2010-01-01")
    end
    OrgGraph::Forgetting.new(@tenant).forget_due
    assert @asked.reload.forgotten?
  end

  should "close a pending request when the person asked is forgotten, and keep what was asked" do
    forget_asked

    request = ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(@request_id) }
    assert_equal "closed", request.status
    assert_equal "How did the launch go?", request.message
  end

  should "record the close on the request's own stream" do
    forget_asked
    stream = ActsAsTenant.with_tenant(@tenant) do
      EventStreamNaming.person_development_stream(@assessee.id, @framework_id)
    end
    closed = Rails.configuration.event_store.read.stream(stream).to_a.select do |event|
      event.class.name.demodulize == "EvidenceRequestClosed" && event.data[:request_id] == @request_id
    end
    assert_equal 1, closed.size
  end

  should "refuse a decline once the request is closed" do
    forget_asked
    ActsAsTenant.with_tenant(@tenant) do
      assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.decline_evidence_request(@assessee.id, @framework_id, @request_id, declined_by_id: @assessee.id)
      end
    end
  end

  should "refuse a new request to the person asked once they are forgotten, naming no one" do
    forget_asked
    error = ActsAsTenant.with_tenant(@tenant) do
      assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.request_evidence(@assessee.id, @framework_id, SecureRandom.uuid_v7, requested_by_id: @assessee.id,
          requestee_person_id: @asked.id, capability_stable_id: SecureRandom.uuid_v7, level_ordinal: 3)
      end
    end
    assert_equal "The person asked can no longer answer.", error.message
  end

  should "leave the requester no open requests" do
    ActsAsTenant.with_tenant(@tenant) { assert_equal 1, EvidenceRequest.open.where(requested_by_id: @assessee.id).count }
    forget_asked
    ActsAsTenant.with_tenant(@tenant) { assert_equal 0, EvidenceRequest.open.where(requested_by_id: @assessee.id).count }
  end
end
