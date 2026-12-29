# frozen_string_literal: true

require "test_helper"
require_relative "../../support/projection_replay"

# Exercises the evidence-request lifecycle end to end: command handler →
# aggregate → events → EvidenceRequests projection → EvidenceRequest read model.
class PersonDevelopment::EvidenceRequestsTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include ActiveSupport::Testing::TimeHelpers

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @handler = PersonDevelopment::CommandHandler.new

    @assessee = create(:person, tenant: @tenant)
    @requestee = create(:person, tenant: @tenant)
    @framework_id = SecureRandom.uuid_v7
    @cap = SecureRandom.uuid_v7
    @handler.assign_to_framework(@assessee.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
    @cycle_id = SecureRandom.uuid_v7
    cycles_handler = AssessmentCycles::CommandHandler.new
    cycles_handler.define_cycle(@cycle_id, @framework_id, "Q1", "regular", 1,
      defined_by: @assessee.id)
    cycles_handler.enroll(@cycle_id, @assessee.id, enrolled_by: @assessee.id)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  def request!(request_id = SecureRandom.uuid_v7, requestee: @requestee, level: 3)
    @handler.request_evidence(@assessee.id, @framework_id, request_id,
      requested_by_id: @assessee.id, requestee_person_id: requestee.id,
      capability_stable_id: @cap, level_ordinal: level, message: "Please help")
    request_id
  end

  context "the assessment sync ping" do
    should "go out once for a response, which stores two events (#638)" do
      id = request!
      pings = []
      Live::AssessmentChannel.stub(:broadcast_replace, ->(*names, **) { pings << names }) do
        @handler.record_evidence_for_request(@assessee.id, @framework_id, id, SecureRandom.uuid_v7,
          responded_by_id: @requestee.id, capability_stable_id: @cap, level_ordinal: 3, source: "peer",
          evidence_type: "peer_feedback", content: "Shipped it", author_id: @requestee.id, valence: "demonstrated")
      end

      assert_equal [ [ @tenant.id, @framework_id, @assessee.id ] ], pings
    end

    should "not go out for a response the aggregate refuses" do
      id = request!
      respond = lambda do
        @handler.record_evidence_for_request(@assessee.id, @framework_id, id, SecureRandom.uuid_v7,
          responded_by_id: @requestee.id, capability_stable_id: @cap, level_ordinal: 3, source: "peer",
          evidence_type: "peer_feedback", content: "Shipped it", author_id: @requestee.id, valence: "demonstrated")
      end
      respond.call
      pings = []
      Live::AssessmentChannel.stub(:broadcast_replace, ->(*names, **) { pings << names }) do
        assert_raises(PersonDevelopment::Aggregate::CommandError) { respond.call }
      end

      assert_empty pings
    end

    should "go out once for a write that stores one event" do
      pings = []
      Live::AssessmentChannel.stub(:broadcast_replace, ->(*names, **) { pings << names }) { request! }

      assert_equal [ [ @tenant.id, @framework_id, @assessee.id ] ], pings
    end
  end

  context "request_evidence" do
    should "project a pending request anchored to the cell" do
      id = request!
      req = EvidenceRequest.find(id)

      assert_equal "pending", req.status
      assert_equal @requestee.id, req.requestee_person_id
      assert_equal @assessee.id, req.requested_by_id
      assert_equal @cap, req.capability_stable_id
      assert_equal 3, req.level_ordinal
      assert_equal "Please help", req.message
      assert_equal @cycle_id, req.cycle_id
    end

    should "reject requesting evidence from yourself" do
      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        request!(requestee: @assessee) # requested_by is the assessee too
      end
      assert_match(/yourself/i, error.message)
    end

    should "allow someone else to request evidence from the assessee" do
      id = SecureRandom.uuid_v7
      @handler.request_evidence(@assessee.id, @framework_id, id,
        requested_by_id: @requestee.id, requestee_person_id: @assessee.id,
        capability_stable_id: @cap, level_ordinal: 3, message: "Add more please")
      assert_equal @assessee.id, EvidenceRequest.find(id).requestee_person_id
    end

    should "reject a duplicate request id" do
      id = request!
      assert_raises(PersonDevelopment::Aggregate::CommandError) { request!(id) }
    end
  end

  context "resolving a request" do
    should "mark it responded and link the evidence" do
      id = request!
      evidence_id = SecureRandom.uuid_v7
      @handler.record_evidence(@assessee.id, @framework_id, evidence_id,
        capability_stable_id: @cap, level_ordinal: 3, source: "peer",
        evidence_type: "peer_feedback", content: "Helped ship the migration", author_id: @requestee.id, valence: "demonstrated")
      @handler.respond_to_evidence_request(@assessee.id, @framework_id, id,
        evidence_id: evidence_id, responded_by_id: @requestee.id)

      req = EvidenceRequest.find(id)
      assert_equal "responded", req.status
      assert_equal evidence_id, req.evidence_id
    end

    should "reject responding with an evidence id that doesn't exist" do
      id = request!
      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.respond_to_evidence_request(@assessee.id, @framework_id, id,
          evidence_id: SecureRandom.uuid_v7, responded_by_id: @requestee.id)
      end
      assert_match(/evidence id/i, error.message)
    end

    should "mark it declined with a reason" do
      id = request!
      @handler.decline_evidence_request(@assessee.id, @framework_id, id,
        declined_by_id: @requestee.id, reason: "Didn't work together")

      req = EvidenceRequest.find(id)
      assert_equal "declined", req.status
      assert_equal "Didn't work together", req.decline_reason
    end

    should "mark it cancelled" do
      id = request!
      @handler.cancel_evidence_request(@assessee.id, @framework_id, id, cancelled_by_id: @assessee.id)
      assert_equal "cancelled", EvidenceRequest.find(id).status
    end

    should "reject acting on an already-resolved request" do
      id = request!
      @handler.cancel_evidence_request(@assessee.id, @framework_id, id, cancelled_by_id: @assessee.id)

      assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.decline_evidence_request(@assessee.id, @framework_id, id, declined_by_id: @requestee.id)
      end
    end
  end

  context "remind_evidence_request" do
    should "stamp the per-kind reminded-at column on the read model" do
      id = request!
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "no_response")

      req = EvidenceRequest.find(id)
      assert_not_nil req.no_response_reminded_at
      assert_nil req.due_soon_reminded_at
      assert_equal req.no_response_reminded_at, req.last_reminded_at
    end

    should "stamp due_soon independently of no_response" do
      id = request!
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "due_soon")

      req = EvidenceRequest.find(id)
      assert_not_nil req.due_soon_reminded_at
      assert_nil req.no_response_reminded_at
    end

    should "reject sending the same kind twice" do
      id = request!
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "no_response")

      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "no_response")
      end
      assert_match(/already sent/i, error.message)
    end

    should "allow the other kind after one was sent" do
      id = request!
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "no_response")
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "due_soon")

      req = EvidenceRequest.find(id)
      assert_not_nil req.no_response_reminded_at
      assert_not_nil req.due_soon_reminded_at
    end

    should "reject an unknown kind" do
      id = request!
      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "overdue")
      end
      assert_match(/unknown reminder kind/i, error.message)
    end

    should "allow repeated manual nudges once the gap passes, with actor attribution" do
      id = nil
      travel_to(5.days.ago) { id = request! }
      travel_to(3.days.ago) do
        @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "manual", nudged_by_id: @assessee.id)
      end
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "manual", nudged_by_id: @assessee.id)

      req = EvidenceRequest.find(id)
      assert_equal %w[manual manual], req.reminder_history.map { |e| e["kind"] }
      assert_equal [ @assessee.id ] * 2, req.reminder_history.map { |e| e["by_id"] }
      assert_not_nil req.last_reminded_at
      assert_nil req.no_response_reminded_at
    end

    should "reject a manual nudge within the gap of the last reminder" do
      id = request!
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "manual", nudged_by_id: @assessee.id)

      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "manual", nudged_by_id: @assessee.id)
      end
      assert_match(/within the last 2 days/i, error.message)
      assert_equal 1, EvidenceRequest.find(id).reminder_history.size
    end

    should "append automatic reminders to the history without an actor" do
      id = request!
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "no_response")

      entry = EvidenceRequest.find(id).reminder_history.sole
      assert_equal "no_response", entry["kind"]
      assert_not_nil entry["at"]
      assert_nil entry["by_id"]
    end

    should "reject reminding a resolved request" do
      id = request!
      @handler.decline_evidence_request(@assessee.id, @framework_id, id, declined_by_id: @requestee.id)

      assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "no_response")
      end
    end

    # The reason reminders are events, not job-written columns: a projection
    # rebuild must reproduce reminder state, or the next sweep re-nudges
    # everyone whose request is still pending.
    should "survive reset! + replay with identical read-model state" do
      id = request!
      @handler.remind_evidence_request(@assessee.id, @framework_id, id, kind: "no_response")

      before_snapshot = snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)
      assert_not_nil before_snapshot[:evidence_requests].first["no_response_reminded_at"]

      PersonDevelopment::Projections::EvidenceRequests.reset!(tenant: @tenant)
      assert_equal 0, EvidenceRequest.count

      Projections::Replayer.replay(
        projection_class: PersonDevelopment::Projections::EvidenceRequests,
        tenant: @tenant
      )

      assert_equal before_snapshot, snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)
    end
  end

  def forget(person, publish: true)
    store = Rails.configuration.event_store
    event = OrgGraph::Events::PersonForgotten.new(data: {
      person_id: person.id, provider: "espalia", effective_on: "2026-12-05", reason: "retention",
      retention_years: 1, requested_by_id: nil
    })
    store.with_metadata(tenant_id: @tenant.id) do
      stream = EventStreamNaming.person_stream(person.id)
      publish ? store.publish(event, stream_name: stream) : store.append(event, stream_name: stream)
    end
    person.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
  end

  def close!(id, requestee: @requestee)
    @handler.close_evidence_request_for_forgotten_requestee(@assessee.id, @framework_id, id,
      requestee_person_id: requestee.id)
  end

  def event_store = Rails.configuration.event_store

  def reconcile = PersonDevelopment::Projections::EvidenceRequests::ForgottenReconciliation.new(@tenant).call

  def statuses = EvidenceRequest.order(:requested_at, :id).pluck(:id, :status).to_h

  context "forgetting the person a request is about" do
    should "close its pending requests and leave the settled ones" do
      pending_id = request!
      declined_id = request!
      @handler.decline_evidence_request(@assessee.id, @framework_id, declined_id, declined_by_id: @requestee.id)

      forget(@assessee)

      assert_equal({ pending_id => "closed", declined_id => "declined" }, statuses)
    end

    should "close a request to the person asked on its own stream, keeping what was asked" do
      id = request!
      forget(@requestee)

      request = EvidenceRequest.find(id)
      assert_equal "closed", request.status
      assert_equal "Please help", request.message
      assert_equal %w[requestee_forgotten], event_store.read.stream(EventStreamNaming.person_development_stream(@assessee.id, @framework_id))
        .of_type(PersonDevelopment::Events::EvidenceRequestClosed).map { it.data[:reason] }
    end

    should "leave a request to the person asked alone when the person it's about is forgotten too" do
      id = request!
      forget(@assessee)
      forget(@requestee)

      assert_equal "closed", EvidenceRequest.find(id).status
      assert_empty event_store.read.stream(EventStreamNaming.person_development_stream(@assessee.id, @framework_id))
        .of_type(PersonDevelopment::Events::EvidenceRequestClosed).to_a
    end

    should "leave a request asking the person about themselves to their own erase, which closes it in the table" do
      id = SecureRandom.uuid_v7
      @handler.request_evidence(@assessee.id, @framework_id, id, requested_by_id: @requestee.id,
        requestee_person_id: @assessee.id, capability_stable_id: @cap, level_ordinal: 3, message: "Add more please")

      assert_equal 0, PersonDevelopment::SyncHandlers::ForgottenRequesteeSync.close_requests_to(@assessee.id)
      assert_equal "pending", EvidenceRequest.find(id).status

      forget(@assessee)

      assert_equal "closed", EvidenceRequest.find(id).status
      assert_empty event_store.read.stream(EventStreamNaming.person_development_stream(@assessee.id, @framework_id))
        .of_type(PersonDevelopment::Events::EvidenceRequestClosed).to_a
    end

    should "refuse an answer by a forgotten person to a request still pending to them, with the closed wording" do
      id = request!
      @requestee.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)

      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.record_evidence_for_request(@assessee.id, @framework_id, id, SecureRandom.uuid_v7,
          responded_by_id: @requestee.id, capability_stable_id: @cap, level_ordinal: 3, source: "peer",
          evidence_type: "peer_feedback", content: "Shipped it", author_id: @requestee.id, valence: "demonstrated")
      end
      assert_equal EvidenceRequest::CLOSED_REFUSAL, error.message
      assert_equal "pending", EvidenceRequest.find(id).status
    end

    should "refuse a request to a forgotten person about themselves as any write about them" do
      @assessee.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)

      assert_raises(PersonDevelopment::ForgottenSubject::Forgotten) do
        @handler.request_evidence(@assessee.id, @framework_id, SecureRandom.uuid_v7, requested_by_id: @requestee.id,
          requestee_person_id: @assessee.id, capability_stable_id: @cap, level_ordinal: 3)
      end
    end

    should "close only the forgetting tenant's rows" do
      id = request!
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) { create(:evidence_request, tenant: other).update_column(:person_id, @assessee.id) }

      forget(@assessee)

      assert_equal "closed", EvidenceRequest.find(id).status
      assert_equal %w[pending], ActsAsTenant.with_tenant(other) { EvidenceRequest.pluck(:status) }
    end

    should "close them again on a rebuild, as live handling did" do
      request!
      settled = request!
      @handler.cancel_evidence_request(@assessee.id, @framework_id, settled, cancelled_by_id: @assessee.id)
      forget(@assessee)
      before = snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)

      PersonDevelopment::Projections::EvidenceRequests.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: PersonDevelopment::Projections::EvidenceRequests, tenant: @tenant)

      assert_equal before, snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)
      assert_equal %w[cancelled closed], statuses.values.sort
    end
  end

  context "closing a request whose requestee was forgotten" do
    should "close it and keep what was asked" do
      id = request!

      assert close!(id)
      request = EvidenceRequest.find(id)
      assert_equal "closed", request.status
      assert_equal "Please help", request.message
    end

    should "refuse an answer once it is closed" do
      id = request!
      close!(id)

      assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.decline_evidence_request(@assessee.id, @framework_id, id, declined_by_id: @requestee.id)
      end
    end

    should "skip a request settled first, or one asking someone else" do
      declined = request!
      @handler.decline_evidence_request(@assessee.id, @framework_id, declined, declined_by_id: @requestee.id)
      someone_else = request!(requestee: create(:person, tenant: @tenant))

      assert_not close!(declined)
      assert_not close!(someone_else)
      assert_not close!(SecureRandom.uuid_v7)
      assert_equal %w[declined pending], statuses.values.sort
    end

    should "close it again on a rebuild" do
      close!(request!)
      before = snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)

      PersonDevelopment::Projections::EvidenceRequests.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: PersonDevelopment::Projections::EvidenceRequests, tenant: @tenant)

      assert_equal before, snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)
      assert_equal %w[closed], statuses.values
    end
  end

  def record_closed(id)
    store = Rails.configuration.event_store
    store.with_metadata(tenant_id: @tenant.id, person_id: @assessee.id, framework_id: @framework_id) do
      store.publish(PersonDevelopment::Events::EvidenceRequestClosed.new(data: { request_id: id, reason: "requestee_forgotten" }),
        stream_name: EventStreamNaming.person_development_stream(@assessee.id, @framework_id))
    end
  end

  context "a recorded close" do
    should "close the request and keep what was asked" do
      id = request!
      record_closed(id)

      request = EvidenceRequest.find(id)
      assert_equal "closed", request.status
      assert_equal "Please help", request.message
    end

    should "refuse an answer afterwards" do
      id = request!
      record_closed(id)

      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.decline_evidence_request(@assessee.id, @framework_id, id, declined_by_id: @requestee.id)
      end
      assert_equal EvidenceRequest::CLOSED_REFUSAL, error.message
    end

    should "leave a request settled first as it is" do
      id = request!
      @handler.decline_evidence_request(@assessee.id, @framework_id, id, declined_by_id: @requestee.id)
      record_closed(id)

      assert_equal "declined", EvidenceRequest.find(id).status
      error = assert_raises(PersonDevelopment::Aggregate::CommandError) do
        @handler.cancel_evidence_request(@assessee.id, @framework_id, id, cancelled_by_id: @assessee.id)
      end
      assert_equal "Evidence request is not pending", error.message
    end

    should "close it again on a rebuild" do
      record_closed(request!)
      before = snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)

      PersonDevelopment::Projections::EvidenceRequests.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: PersonDevelopment::Projections::EvidenceRequests, tenant: @tenant)

      assert_equal before, snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)
      assert_equal %w[closed], statuses.values
    end
  end

  context "the forgotten-requests reconcile" do
    should "close the pending requests about people forgotten before, and close nothing on a second run" do
      pending_id = request!
      responded_id = request!
      @handler.record_evidence_for_request(@assessee.id, @framework_id, responded_id, SecureRandom.uuid_v7,
        responded_by_id: @requestee.id, capability_stable_id: @cap, level_ordinal: 3, source: "peer",
        evidence_type: "peer_feedback", content: "Shipped it", author_id: @requestee.id, valence: "demonstrated")
      asked_only = SecureRandom.uuid_v7
      other = create(:person, tenant: @tenant)
      @handler.assign_to_framework(other.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      @handler.request_evidence(other.id, @framework_id, asked_only, requested_by_id: other.id,
        requestee_person_id: @assessee.id, capability_stable_id: @cap, level_ordinal: 3)
      forget(@assessee, publish: false)

      assert_equal 1, reconcile.changed
      assert_equal({ pending_id => "closed", responded_id => "responded", asked_only => "pending" }, statuses)
      assert_equal 0, reconcile.changed
    end

    should "leave the table as a full rebuild with this code writes it" do
      request!
      cancelled = request!
      @handler.cancel_evidence_request(@assessee.id, @framework_id, cancelled, cancelled_by_id: @assessee.id)
      forget(@assessee, publish: false)
      assert_includes statuses.values, "pending"

      reconcile
      reconciled = snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)

      PersonDevelopment::Projections::EvidenceRequests.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: PersonDevelopment::Projections::EvidenceRequests, tenant: @tenant)

      assert_equal reconciled, snapshot_read_models(PersonDevelopment::Projections::EvidenceRequests, @tenant)
      assert_equal %w[cancelled closed], statuses.values.sort
    end
  end
end
