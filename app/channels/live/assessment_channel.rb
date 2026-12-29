# frozen_string_literal: true

# An assessment page's sync signal: whoever may open that assessment.
# Named by tenant, framework and person.
class Live::AssessmentChannel < Live::TenantChannel
  SIGNAL_ID = "assessment-sync-signal"

  # Sends the signal once the surrounding transaction commits. The names come
  # from the event's metadata, never the current tenant, so a projection run
  # outside a request still reaches the page.
  #
  # @param event [RubyEventStore::Event] carries tenant_id, framework_id and person_id in its metadata
  # @return [void]
  def self.broadcast_sync(event)
    return if Projections::Replayer.replay_mode?

    names = event.metadata.values_at(:tenant_id, :framework_id, :person_id)
    pending = ActiveSupport::IsolatedExecutionState[:assessment_sync_pending]
    pending ? pending << names : schedule_sync(names)
  end

  # Sends one signal per assessment for everything the block writes, however
  # many events it stores. The signals are scheduled even when the block
  # raises: a transaction that rolls back drops them, and a write outside one
  # has already stored its events.
  #
  # @yield the write
  # @return [Object] the block's value
  def self.coalescing
    return yield if ActiveSupport::IsolatedExecutionState[:assessment_sync_pending]

    pending = ActiveSupport::IsolatedExecutionState[:assessment_sync_pending] = Set.new
    yield
  ensure
    if pending
      ActiveSupport::IsolatedExecutionState[:assessment_sync_pending] = nil
      pending.each { schedule_sync(it) }
    end
  end

  def self.schedule_sync(names)
    ActiveRecord.after_all_transactions_commit do
      broadcast_replace(
        *names,
        target: SIGNAL_ID,
        html: %(<div id="#{SIGNAL_ID}" class="hidden" data-assessment-sync-target="signal" ) +
              %(data-updated-at="#{Time.current.to_f}"></div>)
      )
    rescue UnnamedStream
      raise
    rescue => e
      Rails.logger.warn("[#{name}] Broadcast failed: #{e.class}")
    end
  end

  private_class_method :schedule_sync

  private

  def part_count = 3

  def permitted?(context, framework_id, person_id)
    assignment = PersonFrameworkAssignment.find_by(framework_id:, person_id:)
    assignment.present? && AssessmentPolicy.new(context, assignment).show?
  end
end
