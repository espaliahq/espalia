# frozen_string_literal: true

# Loads and saves the one aggregate a tenant keeps in a single stream, under
# that stream's lock. A subclass names the aggregate and the stream.
#
# Every write takes a Postgres advisory lock on the stream name, so two
# commands, or a command and a projection's reset, never interleave.
#
# @example
#   class AccountGrants::Repository < TenantStreams::Repository
#     private
#     def new_aggregate = AccountGrants::Aggregate.new
#     def stream_name(tenant) = EventStreamNaming.tenant_account_grants_stream(tenant:)
#   end
class TenantStreams::Repository
  class NoTransaction < StandardError; end

  # @param event_store [RubyEventStore::Client] the replay's store during a rebuild, so a
  #   projection's reset folds what the replay reads
  def initialize(event_store: Projections::Replayer.event_store)
    @event_store = event_store
    @repository = Projections::GuardedRepository.new(event_store, refusal: "These settings are being rebuilt; try again in a minute.")
  end

  # Loads the aggregate under the lock, yields it, then appends what it applied.
  #
  # @yieldparam aggregate [AggregateRoot]
  # @return [AggregateRoot] the aggregate, with its new events applied
  def with_aggregate(&block)
    tenant = current_tenant!
    aggregate = new_aggregate
    @event_store.with_metadata({ tenant_id: tenant.id }) do
      ActiveRecord::Base.transaction do
        lock_stream(tenant)
        @repository.with_aggregate(aggregate, stream_name(tenant), &block)
      end
    end
    aggregate
  end

  # Yields the aggregate as it stands, holding the lock until the block
  # returns, so a projection's reset can write from it without a command
  # landing in between.
  #
  # @yieldparam aggregate [AggregateRoot]
  # @return [Object] the block's value
  def reading_locked
    tenant = current_tenant!
    ActiveRecord::Base.transaction do
      lock_stream(tenant)
      yield @repository.load(new_aggregate, stream_name(tenant))
    end
  end

  # Takes the lock {#reading_locked} takes, without loading the aggregate,
  # and holds it until the caller's transaction ends.
  #
  # @return [void]
  # @raise [NoTransaction] outside a transaction, where the lock would end at once
  def hold
    raise NoTransaction, "hold must run inside a transaction" unless ActiveRecord::Base.connection.current_transaction.joinable?

    take_lock(current_tenant!)
  end

  # @return [AggregateRoot] the aggregate as it stands, read without the lock
  def load_aggregate
    @repository.load(new_aggregate, stream_name(current_tenant!))
  end

  private

  # @return [AggregateRoot] a fresh aggregate for this stream
  def new_aggregate
    raise NotImplementedError, "#{self.class} must define #new_aggregate"
  end

  # @param tenant [Tenant]
  # @return [String] the stream name, from EventStreamNaming
  def stream_name(tenant)
    raise NotImplementedError, "#{self.class} must define #stream_name"
  end

  # The expected version only catches a write between load and store; the
  # lock also holds the no-op checks the aggregate makes, such as a duplicate add.
  def lock_stream(tenant) = take_lock(tenant)

  def take_lock(tenant)
    sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(hashtextextended(?, 0))", lock_key(tenant) ])
    ActiveRecord::Base.connection.execute(sql)
  end

  # @param tenant [Tenant]
  # @return [String] the name the lock hashes; a moved stream keeps its old one
  def lock_key(tenant) = stream_name(tenant)

  def current_tenant!
    ActsAsTenant.current_tenant or raise ArgumentError, "No tenant context available"
  end
end
