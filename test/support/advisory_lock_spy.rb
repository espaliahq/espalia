# frozen_string_literal: true

# Records, in the order taken inside a block, the stream locks
# {OrgGraph::Repository} takes as [stream, shared] pairs, and each lock on a
# tenant's row as [:tenant_row, mode], such as "UPDATE" or "SHARE".
module AdvisoryLockSpy
  TENANT_ROW_LOCK = /\bFROM "tenants" .*\bFOR (NO KEY UPDATE|KEY SHARE|UPDATE|SHARE)\b/m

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
    rows = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      mode = payload[:sql][TENANT_ROW_LOCK, 1]
      taken << [ :tenant_row, mode ] if mode && Thread.current[:advisory_lock_spy]
    end
    yield
    taken
  ensure
    ActiveSupport::Notifications.unsubscribe(rows) if rows
    Thread.current[:advisory_lock_spy] = nil
  end
end
