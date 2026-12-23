# frozen_string_literal: true

# Holds back a release of a thread's connection while a projection hold runs
# on it ({ProjectionVersion.keep_for_hold?}), as a checkin callback cannot
# refuse a checkin. docs/guidelines/event-sourcing.md names it for a Rails
# upgrade, and test/initializers/projection_session_locks_test.rb fails if
# the method it wraps, or another internal a hold relies on, changes its name
# or arguments.
module ProjectionSessionLocks; end

module ProjectionSessionLocks::KeepsHeldConnection
  # @param existing_lease [ActiveRecord::ConnectionAdapters::ConnectionPool::Lease, nil]
  # @return [Object] false while a hold runs on the connection; otherwise Rails' own result
  def release_connection(existing_lease = nil)
    return super if discarded?

    held = active_connection
    return false if held && ProjectionVersion.keep_for_hold?(held)

    super
  end
end

# Rails runs checkin callbacks before the pool counts the connection idle, so
# no other thread can take it while it is closed.
ActiveSupport.on_load(:active_record) do
  ActiveRecord::ConnectionAdapters::ConnectionPool.prepend(ProjectionSessionLocks::KeepsHeldConnection)
  ActiveRecord::ConnectionAdapters::AbstractAdapter.set_callback(:checkin, :before) do |adapter|
    ProjectionVersion.let_go_at_checkin(adapter)
  end
end
