# frozen_string_literal: true

# Synchronous projection that materialises {EvidenceRequest} rows from the
# PersonDevelopment stream. Sole writer of the `evidence_requests` table.
#
# Sends the same {Live::AssessmentChannel} signal as the other PD
# projections, so an open assessment / evidence view reloads when a request
# changes.
#
# The Org Graph's `PersonForgotten` closes the pending requests about that
# person. The aggregate still holds them as pending, and
# {PersonDevelopment::ForgottenSubject} refuses every write on a forgotten
# person, so the two never disagree about a write
# ([#627](https://github.com/espaliahq/espalia/issues/627)).
#
# A request to a forgotten person closes on its own stream instead, through
# `EvidenceRequestClosed` ([#764](https://github.com/espaliahq/espalia/issues/764)).
class PersonDevelopment::Projections::EvidenceRequests
  # Stable identifier; natural key in `projection_versions.name`.
  PROJECTION_NAME = "person_development/evidence_requests"

  # Bump when reset!/handler logic would produce different state for past events.
  CODE_VERSION = 1

  # @return [Array<Class>] event classes this projection handles
  def self.handled_events
    [
      PersonDevelopment::Events::EvidenceRequested,
      PersonDevelopment::Events::EvidenceRequestResponded,
      PersonDevelopment::Events::EvidenceRequestDeclined,
      PersonDevelopment::Events::EvidenceRequestCancelled,
      PersonDevelopment::Events::EvidenceRequestClosed,
      PersonDevelopment::Events::EvidenceRequestReminderSent,
      OrgGraph::Events::PersonForgotten
    ]
  end

  # @param tenant [Tenant]
  def self.reset!(tenant:)
    ActsAsTenant.with_tenant(tenant) { EvidenceRequest.where(tenant_id: tenant.id).delete_all }
  end

  # Closes the pending requests about people forgotten before this projection
  # handled `PersonForgotten`, so the table matches what a rebuild writes
  # without a `CODE_VERSION` bump (the exception in event-sourcing.md's bump
  # rules). Predeploy runs it through `events:reconcile`; a second run closes
  # nothing.
  class ForgottenReconciliation
    # @param tenant [Tenant]
    def initialize(tenant)
      @tenant = tenant
    end

    # @return [TenantStreams::Reconciliation::Report] `changed` counts the rows closed
    def call
      closed = ActsAsTenant.with_tenant(@tenant) do
        EvidenceRequest.pending.where(person_id: Person.forgotten.select(:id))
          .update_all(status: "closed", updated_at: Time.current)
      end
      TenantStreams::Reconciliation::Report.new(added: 0, removed: 0, changed: closed)
    end
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    with_tenant(event) do
      handle(event)
      broadcast_assessment_sync(event) unless event.is_a?(OrgGraph::Events::PersonForgotten)
    end
  end

  private

  def handle(event)
    case event
    when PersonDevelopment::Events::EvidenceRequested then handle_requested(event)
    when PersonDevelopment::Events::EvidenceRequestResponded then handle_responded(event)
    when PersonDevelopment::Events::EvidenceRequestDeclined then handle_declined(event)
    when PersonDevelopment::Events::EvidenceRequestCancelled then handle_cancelled(event)
    when PersonDevelopment::Events::EvidenceRequestClosed then handle_closed(event)
    when PersonDevelopment::Events::EvidenceRequestReminderSent then handle_reminder_sent(event)
    when OrgGraph::Events::PersonForgotten then handle_forgotten(event)
    end
  end

  def handle_requested(event)
    # cycle_id was introduced with the event payload that can populate it.
    # Historical events lack the key and therefore replay to the column's
    # existing nil value, so this additive attribution needs no version bump.
    request = EvidenceRequest.find_or_initialize_by(id: event.data[:request_id])
    request.assign_attributes(
      tenant_id: event.metadata[:tenant_id],
      person_id: event.metadata[:person_id],
      framework_id: event.metadata[:framework_id],
      cycle_id: event.data[:cycle_id],
      requested_by_id: event.data[:requested_by_id],
      requestee_person_id: event.data[:requestee_person_id],
      capability_stable_id: event.data[:capability_stable_id],
      level_ordinal: event.data[:level_ordinal],
      message: event.data[:message],
      due_at: event.data[:due_at],
      status: "pending",
      requested_at: event.metadata[:timestamp]
    )
    request.save!
  end

  def handle_responded(event)
    EvidenceRequest.where(id: event.data[:request_id]).update_all(
      status: "responded",
      evidence_id: event.data[:evidence_id],
      responded_at: event.metadata[:timestamp],
      updated_at: Time.current
    )
  end

  def handle_declined(event)
    EvidenceRequest.where(id: event.data[:request_id]).update_all(
      status: "declined",
      decline_reason: event.data[:reason],
      declined_at: event.metadata[:timestamp],
      updated_at: Time.current
    )
  end

  def handle_cancelled(event)
    EvidenceRequest.where(id: event.data[:request_id]).update_all(
      status: "cancelled",
      cancelled_at: event.metadata[:timestamp],
      updated_at: Time.current
    )
  end

  def handle_closed(event)
    EvidenceRequest.pending.where(id: event.data[:request_id]).update_all(status: "closed", updated_at: Time.current)
  end

  def handle_forgotten(event)
    EvidenceRequest.pending.where(person_id: event.data[:person_id])
      .update_all(status: "closed", updated_at: Time.current)
  end

  AUTO_REMINDER_COLUMNS = {
    "no_response" => :no_response_reminded_at,
    "due_soon" => :due_soon_reminded_at
  }.freeze

  def handle_reminder_sent(event)
    request = EvidenceRequest.find_by(id: event.data[:request_id])
    return if request.nil?

    at = event.metadata[:timestamp]
    entry = { "kind" => event.data[:kind], "at" => at.iso8601 }
    entry["by_id"] = event.data[:nudged_by_id] if event.data[:nudged_by_id].present?

    updates = {
      reminder_history: request.reminder_history + [ entry ],
      last_reminded_at: at,
      updated_at: Time.current
    }
    column = AUTO_REMINDER_COLUMNS[event.data[:kind]]
    updates[column] = at if column
    request.update_columns(updates)
  end

  def broadcast_assessment_sync(event) = Live::AssessmentChannel.broadcast_sync(event)

  def with_tenant(event, &)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id]), &)
  end
end
