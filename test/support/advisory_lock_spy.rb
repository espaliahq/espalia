# frozen_string_literal: true

# Records, in the order taken inside a block, the stream locks
# {OrgGraph::Repository} takes as [stream, shared] pairs, each lock on a
# tenant's row as [:tenant_row, mode], such as "UPDATE" or "SHARE", or
# "WRITE" for an UPDATE statement, and each advisory key tried without
# waiting as [:try_key, key].
module AdvisoryLockSpy
  TENANT_ROW_LOCK = /\ASELECT "tenants"\.\S+ FROM "tenants" .*\bFOR (NO KEY UPDATE|KEY SHARE|UPDATE|SHARE)\s*\z/m
  TENANT_ROW_WRITE = /\AUPDATE "tenants" SET\b/
  TRY_KEY = /\ASELECT pg_try_advisory_xact_lock\((-?\d+)\)/

  module Recording
    private

    def lock_stream(stream, shared: false)
      Thread.current[:advisory_lock_spy]&.push([ stream, shared ])
      super
    end
  end
  OrgGraph::Repository.prepend(Recording)

  def locks_taken
    taken = Thread.current[:advisory_lock_spy] = []
    queries = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      next unless Thread.current[:advisory_lock_spy]

      sql = payload[:sql]
      if (mode = sql[TENANT_ROW_LOCK, 1]) then taken << [ :tenant_row, mode ]
      elsif sql.match?(TENANT_ROW_WRITE) then taken << [ :tenant_row, "WRITE" ]
      elsif (key = sql[TRY_KEY, 1]) then taken << [ :try_key, Integer(key) ]
      end
    end
    yield
    taken
  ensure
    ActiveSupport::Notifications.unsubscribe(queries) if queries
    Thread.current[:advisory_lock_spy] = nil
  end
end
