# frozen_string_literal: true

# Loads and stores PersonDevelopment aggregates via RailsEventStore.
#
# Uses EventStreamNaming to build tenant-namespaced stream names.
# Injects tenant_id into event metadata automatically.
#
class PersonDevelopment::Repository
  # Another write to the same person's stream landed between this one's load
  # and its store, so nothing was stored. A subclass, so the retries that
  # rescue the store's own error still catch it.
  class VersionConflict < RubyEventStore::WrongExpectedEventVersion; end

  VERSION_CONFLICT = "Another change to this person's assessment landed at the same moment, so yours wasn't saved. Please try again."

  # @param event_store [RailsEventStore::JSONClient] defaults to global config
  def initialize(event_store: Rails.configuration.event_store)
    @event_store = event_store
    @repository = Projections::GuardedRepository.new(event_store, refusal: "This assessment is being rebuilt; try again in a minute.")
  end

  # The writes a forgotten person's stream still takes. Each call that skips
  # the refusal names one; an append from it races the erase unlocked, so
  # its events must carry nothing about the person that the erase removes.
  FORGOTTEN_ALLOWED = %i[framework_migration cycle_ending offboarding author_withdrawal].freeze

  # Loads the person development aggregate, yields it, and stores any new events.
  #
  # @param person_id [String] UUID of the person
  # @param framework_id [String] UUID of the framework
  # @param forgotten [Symbol, nil] the reason from {FORGOTTEN_ALLOWED} this
  #   write goes ahead for a forgotten person; nil refuses them
  # @param writer [String, nil] the person making the change, when it's
  #   someone other than the subject: their row is held first and a forgotten
  #   writer refused, as their erase holds them before the streams it touches
  # @yield [PersonDevelopment::Aggregate] the loaded aggregate
  # @raise [PersonDevelopment::ForgottenSubject::Forgotten] when the person or the writer has been forgotten
  # @raise [VersionConflict] when another write to the stream landed first
  def with_person_development(person_id, framework_id, forgotten: nil, writer: nil, &block)
    raise ArgumentError, "unknown forgotten-person exception #{forgotten.inspect}" if forgotten && !FORGOTTEN_ALLOWED.include?(forgotten)
    raise ArgumentError, "a forgotten-person exception takes no writer" if forgotten && writer

    stream = EventStreamNaming.person_development_stream(person_id, framework_id)
    tenant = ActsAsTenant.current_tenant
    raise ArgumentError, "No tenant context available" unless tenant

    store = lambda do
      Live::AssessmentChannel.coalescing do
        ProjectionVersion.writing_stream(stream, what: "This assessment") do
          @event_store.with_metadata(tenant_id: tenant.id, person_id: person_id, framework_id: framework_id) do
            @repository.with_aggregate(PersonDevelopment::Aggregate.new, stream, &block)
          end
        end
      end
    end
    # An exception opens no transaction of its own, so its handlers and
    # broadcasts run exactly as they did before the refusal existed.
    return store.call if forgotten

    Person.transaction do
      PersonDevelopment::ForgottenSubject.refuse_writer!(writer) if writer && writer != person_id
      PersonDevelopment::ForgottenSubject.refuse!(person_id)
      store.call
    end
  rescue RubyEventStore::WrongExpectedEventVersion
    raise VersionConflict, VERSION_CONFLICT
  end

  # @param person_id [String] UUID of the person
  # @param framework_id [String] UUID of the framework
  # @return [PersonDevelopment::Aggregate] the aggregate as its stream stands
  def load(person_id, framework_id)
    @repository.load(PersonDevelopment::Aggregate.new, EventStreamNaming.person_development_stream(person_id, framework_id))
  end
end
