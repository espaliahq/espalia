# frozen_string_literal: true

require "test_helper"

# A forget and an answer to a pending request about the same person, on two
# connections. Each order runs the first write to its commit point and holds
# it there. The second waits on the person's row before it touches any
# evidence_requests row, so the erase that closes the request and the write
# that answers it never hold one each.
class OrgGraph::ForgettingRequestLockingTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze
  TODAY = Date.new(2033, 11, 13)

  setup do
    @users = []
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      @users << create(:tenant_user, tenant: @tenant, role: :admin).user
      @leaver = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1")
      @asked = create(:person, tenant: @tenant)
      org_graph = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      org_graph.sync_person(@leaver.id, **PROVENANCE, employment_status: "employed")
      org_graph.sync_person(@leaver.id, **PROVENANCE, employment_status: "left", left_on: "2026-10-01")

      @handler = PersonDevelopment::CommandHandler.new
      @framework_id = SecureRandom.uuid_v7
      @capability = SecureRandom.uuid_v7
      @request_id = SecureRandom.uuid_v7
      @handler.assign_to_framework(@leaver.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      @handler.request_evidence(@leaver.id, @framework_id, @request_id, requested_by_id: @leaver.id,
        requestee_person_id: @asked.id, capability_stable_id: @capability, level_ordinal: 3)
    end
  end

  teardown { erase_tenant }

  {
    "an answer" => :respond,
    "a decline" => :decline
  }.each do |label, write|
    context "a forget and #{label} to a pending request about the person" do
      should "make the forget wait on the person's row, then close nothing the write settled" do
        settled, forgot = in_order(-> { send(write) }, forget, waits_on: "people")

        assert_equal :stored, settled
        assert forgot
        assert @leaver.reload.forgotten?
        assert_equal(write == :respond ? "responded" : "declined", status)
      end

      should "make the write wait on the person's row, then refuse it as closed" do
        _, refused = in_order(forget, -> { send(write) }, waits_on: "people")

        assert_equal :refused, refused
        assert_equal "closed", status
      end
    end
  end

  private

  def respond
    ActsAsTenant.with_tenant(@tenant) do
      @handler.record_evidence_for_request(@leaver.id, @framework_id, @request_id, SecureRandom.uuid_v7,
        responded_by_id: @asked.id, capability_stable_id: @capability, level_ordinal: 3, source: "peer",
        evidence_type: "peer_feedback", content: "Shipped it", author_id: @asked.id, valence: "demonstrated")
    end
    :stored
  rescue PersonDevelopment::ForgottenSubject::Forgotten
    :refused
  end

  def decline
    ActsAsTenant.with_tenant(@tenant) do
      @handler.decline_evidence_request(@leaver.id, @framework_id, @request_id, declined_by_id: @asked.id)
    end
    :stored
  rescue PersonDevelopment::ForgottenSubject::Forgotten
    :refused
  end

  def forget
    lambda do
      admin = ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by!(role: "admin", person_id: nil) }
      requested_by = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
      OrgGraph::Forgetting.new(@tenant, hris: nil).forget(@leaver.id, requested_by:, on: TODAY)
    end
  end

  def status = ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(@request_id).status }

  # Runs `first` on its own connection to its commit point and holds it there
  # while `second` starts on another, until `second` waits on a row of
  # `waits_on`. Then commits `first` and returns both results.
  def in_order(first_write, second_write, waits_on:)
    started = Queue.new
    finish = Queue.new
    holder = Thread.new do
      on_another_connection do |connection|
        connection.transaction do
          first_write.call
        ensure
          started << true
          finish.pop
        end
      end
    end
    unless started.pop(timeout: 15)
      holder.join unless holder.alive?
      flunk "the first write never reached its commit point"
    end

    pids = Queue.new
    follower = Thread.new { on_another_connection { |connection| pids << backend_pid(connection); second_write.call } }
    assert_equal waits_on, waiting_on(pids, follower)
    finish << true
    [ holder.value, follower.value ]
  ensure
    finish << true
    [ holder, follower ].compact.each { it.join(30) || it.kill }
  end

  def backend_pid(connection) = connection.select_value("SELECT pg_backend_pid()")

  # Polls until the worker's backend waits on a row lock, and returns the
  # table of that row. A row-lock waiter holds the tuple lock while it waits.
  def waiting_on(pids, worker, within: 15)
    pid = pids.pop(timeout: within) or flunk "the worker never reported its connection"
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    blocked = Person.sanitize_sql_array([ "SELECT 1 FROM pg_locks WHERE pid = ? AND NOT granted", pid ])
    until Person.uncached { Person.connection.select_value(blocked) }
      flunk "the worker finished without waiting" unless worker.alive?
      flunk "the worker never waited for a lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
    row = Person.sanitize_sql_array([ "SELECT relation::regclass::text FROM pg_locks WHERE pid = ? AND locktype = 'tuple'", pid ])
    Person.uncached { Person.connection.select_value(row) }
  end

  def on_another_connection
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      connection.execute("SET lock_timeout = '15s'")
      yield connection
    ensure
      connection.execute("RESET lock_timeout")
    end
  end

  def erase_tenant
    return unless @tenant

    connection = ActiveRecord::Base.connection
    streams = connection.quote("tenant-#{@tenant.id}/%")
    connection.execute(<<~SQL)
      WITH linked AS (SELECT event_id FROM event_store_events_in_streams WHERE stream LIKE #{streams}),
           unlinked AS (DELETE FROM event_store_events_in_streams WHERE event_id IN (SELECT event_id FROM linked))
      DELETE FROM event_store_events WHERE event_id IN (SELECT event_id FROM linked)
    SQL
    users = @users.map(&:id) + TenantUser.unscoped.where(tenant_id: @tenant.id).pluck(:user_id)
    scoped = connection.tables.select { connection.column_exists?(it, :tenant_id) }
    5.times do
      scoped = scoped.reject do |table|
        connection.execute(Tenant.sanitize_sql_array([ "DELETE FROM #{connection.quote_table_name(table)} WHERE tenant_id = ?", @tenant.id ]))
      rescue ActiveRecord::InvalidForeignKey
        false
      end
    end
    User.where(id: users.compact).delete_all
    @tenant.delete
  end
end
