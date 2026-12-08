# frozen_string_literal: true

# Puts projections in the state a rebuild leaves them in while it runs: their
# lock held by another database session, as the rake task holds it, and their
# tables reset for the tenant. Transactional tests share one connection, so
# the lock needs a PG connection of its own, released before it closes.
module RebuildLock
  # @param tenant [Tenant]
  # @param projections [Array<Class>] projection classes
  # @yield while the rebuild holds their locks
  def while_rebuilding(tenant, *projections)
    rebuild = rebuild_connection
    rebuild.exec("SET lock_timeout = '10s'") # a write that never lets go fails the test, not hangs it
    projections.each do |projection|
      rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.lock_key(projection::PROJECTION_NAME)})")
      ActsAsTenant.with_tenant(tenant) { projection.reset!(tenant:) }
    end
    yield
  rescue Exception => failure # rubocop:disable Lint/RescueException -- only noted for the ensure, then re-raised
    raise
  ensure
    finish_rebuild(rebuild, failure)
  end

  # Holds one aggregate stream as a per-stream rebuild holds it, so writes
  # to it refuse until the block ends.
  #
  # @param stream [String] the stream's name
  # @yield while the rebuild holds it
  def while_rebuilding_stream(stream)
    rebuild = rebuild_connection
    rebuild.exec("SELECT pg_advisory_lock(#{ProjectionVersion.stream_lock_key(stream)})")
    yield
  rescue Exception => failure # rubocop:disable Lint/RescueException -- only noted for the ensure, then re-raised
    raise
  ensure
    finish_rebuild(rebuild, failure)
  end

  # Finishes the rebuild: replays each projection for the tenant.
  #
  # @param tenant [Tenant]
  # @param projections [Array<Class>]
  def replay(tenant, *projections)
    ActsAsTenant.with_tenant(tenant) do
      projections.each { Projections::Replayer.replay(projection_class: it, tenant:) }
    end
  end

  private

  def rebuild_connection
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    PG.connect({ dbname: config[:database], user: config[:username], password: config[:password],
                 host: config[:host], port: config[:port] }.compact)
  end

  # Closing alone frees the locks only once the backend exits, after we return.
  def finish_rebuild(rebuild, failure)
    rebuild.exec("SELECT pg_advisory_unlock_all()") if rebuild && !rebuild.finished?
  rescue StandardError => e
    raise unless failure

    warn "RebuildLock: unlock failed after #{failure.class}: #{e.message}"
  ensure
    rebuild&.close
  end
end
