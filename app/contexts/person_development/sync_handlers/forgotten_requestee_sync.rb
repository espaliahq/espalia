# frozen_string_literal: true

# Closes the pending requests to a person when they are forgotten, on each
# request's own stream ([#764](https://github.com/espaliahq/espalia/issues/764)).
# The requests about them close in the table alone ({PersonDevelopment::Projections::EvidenceRequests}).
#
# Subscribed, never replayed: it dispatches commands. It runs inside the
# erase's transaction, after the forgotten person's row is held FOR UPDATE.
# Each close takes the row of the person the request is about FOR KEY SHARE
# and then their stream, as every development write does. A new request
# takes the person asked's row first, so it waits for the erase.
#
# The requests are picked from the table before their streams are held, so
# an answer, decline or cancel can land first. The aggregate skips a request
# that is no longer pending, and a lost append retries on the stream as it
# now stands. A third lost append raises and rolls the erase back.
class PersonDevelopment::SyncHandlers::ForgottenRequesteeSync
  # @return [Array<Class>]
  def self.handled_events = [ OrgGraph::Events::PersonForgotten ]

  # Closes every pending request to the person whose subject is remembered.
  # A request about someone forgotten is already closed in the table, and
  # its stream refuses writes. One about the person themselves is left out
  # by id, as their `forgotten_at` is not yet set during the erase.
  #
  # @param person_id [String] the person forgotten
  # @return [Integer] how many requests closed
  def self.close_requests_to(person_id)
    handler = PersonDevelopment::CommandHandler.new
    EvidenceRequest.pending.about_remembered.where(requestee_person_id: person_id).where.not(person_id:)
      .order(:person_id, :id).pluck(:person_id, :framework_id, :id)
      .count { |subject_id, framework_id, request_id| close(handler, subject_id, framework_id, request_id, person_id) }
  end

  # The pending requests to people forgotten before this handler ran, which
  # `evidence:requests:forgotten_requestees` closes. Scoped to the current tenant.
  #
  # @return [ActiveRecord::Relation<EvidenceRequest>]
  def self.left_open
    EvidenceRequest.pending.about_remembered.where(requestee_person_id: Person.forgotten.select(:id))
  end

  # Closes {.left_open} as the erase would have. Safe to rerun: a closed
  # request is no longer pending.
  #
  # @return [Integer] how many requests closed
  def self.close_left_open
    left_open.distinct.pluck(:requestee_person_id).sum { close_requests_to(it) }
  end

  # @param event [RubyEventStore::Event]
  def call(event)
    ActsAsTenant.with_tenant(Tenant.find(event.metadata[:tenant_id])) do
      self.class.close_requests_to(event.data[:person_id])
    end
  end

  def self.close(handler, subject_id, framework_id, request_id, person_id)
    attempts = 0
    begin
      attempts += 1
      EvidenceRequest.transaction(requires_new: true) do
        handler.close_evidence_request_for_forgotten_requestee(subject_id, framework_id, request_id,
                                                               requestee_person_id: person_id)
      end
    rescue RubyEventStore::WrongExpectedEventVersion
      retry if attempts < PersonDevelopment::SuggestionWrites::ATTEMPTS
      raise
    rescue PersonDevelopment::ForgottenSubject::Forgotten
      false
    end
  end
  private_class_method :close
end
