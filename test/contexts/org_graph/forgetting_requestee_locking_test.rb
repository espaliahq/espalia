# frozen_string_literal: true

require "test_helper"

# A forget of the person asked and a write to their pending request, or a new
# request to them or by them, on two connections. Each order holds the first write at its commit point until
# the second waits on it. The erase commits either way: it skips a request
# settled first, and a write that comes second finds the request closed
# ([#764](https://github.com/espaliahq/espalia/issues/764)).
class OrgGraph::ForgettingRequesteeLockingTest < ActiveSupport::TestCase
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
      @asked = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1")
      @assessee = create(:person, tenant: @tenant)
      org_graph = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      org_graph.sync_person(@asked.id, **PROVENANCE, employment_status: "employed")
      org_graph.sync_person(@asked.id, **PROVENANCE, employment_status: "left", left_on: "2026-10-01")

      @handler = PersonDevelopment::CommandHandler.new
      @framework_id = SecureRandom.uuid_v7
      @capability = SecureRandom.uuid_v7
      @request_id = SecureRandom.uuid_v7
      @handler.assign_to_framework(@assessee.id, @framework_id, SecureRandom.uuid_v7, SecureRandom.uuid_v7)
      @handler.request_evidence(@assessee.id, @framework_id, @request_id, requested_by_id: @assessee.id,
        requestee_person_id: @asked.id, capability_stable_id: @capability, level_ordinal: 3, message: "How did it go?")
    end
  end

  teardown { erase_tenant }

  {
    "an answer" => [ :respond, "responded" ],
    "a decline" => [ :decline, "declined" ],
    "a cancel" => [ :cancel, "cancelled" ]
  }.each do |label, (write, settled_status)|
    context "a forget of the person asked and #{label}" do
      should "commit the forget and close nothing the write settled first" do
        settled, forgot = in_order(-> { send(write) }, forget)

        assert_equal :stored, settled
        assert forgot
        assert @asked.reload.forgotten?
        assert_equal settled_status, status
        assert_empty closes
      end

      should "commit the forget, then leave the write nothing to settle" do
        forgot, second = in_order(forget, -> { send(write) })

        assert forgot
        assert_includes %i[refused conflict], second
        assert_equal "closed", status
        assert_equal 1, closes.size
        assert_equal "How did it go?", ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(@request_id).message }
      end
    end
  end

  context "a forget of the person asked and a new request to them" do
    should "close a request that committed first" do
      asked, forgot = in_order(-> { ask_again }, forget)

      assert_equal :stored, asked
      assert forgot
      assert_equal "closed", status(@new_request_id)
      assert_equal 2, closes.size
    end

    should "refuse a request that comes second" do
      forgot, asked = in_order(forget, -> { ask_again })

      assert forgot
      assert_equal :refused, asked
      assert_equal PersonDevelopment::CommandHandler::ASKED_FORGOTTEN, @refusal
      assert_not ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.exists?(@new_request_id) }
    end
  end

  context "a forget of the person asked and a new request they make about the same person" do
    should "commit the forget after a request that committed first" do
      asked, forgot = in_order(-> { ask_as_the_forgotten }, forget)

      assert_equal :stored, asked
      assert forgot
      assert_equal "closed", status
      assert_equal "pending", status(@new_request_id)
    end

    should "refuse a request that waits for the erase" do
      forgot, asked = in_order(forget, -> { ask_as_the_forgotten })

      assert forgot
      assert_equal :refused, asked
      assert_equal "closed", status
      assert_not ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.exists?(@new_request_id) }
    end

    should "hold a request made between the erase's lock and its closes, and commit the erase" do
      locked = Queue.new
      go = Queue.new
      sync = PersonDevelopment::SyncHandlers::ForgottenRequesteeSync
      closes_after_go = sync.method(:close_requests_to)
      pause = lambda do |person_id|
        locked << true
        go.pop(timeout: 30)
        closes_after_go.call(person_id)
      end

      sync.stub(:close_requests_to, pause) do
        eraser = Thread.new { on_another_connection { forget.call } }
        locked.pop(timeout: 15) or flunk "the erase never reached its closes"
        pids = Queue.new
        requester = Thread.new { on_another_connection { |connection| pids << backend_pid(connection); ask_as_the_forgotten } }
        wait_until_blocked(pids, requester)
        go << true

        assert eraser.value
        assert_equal :refused, requester.value
      ensure
        go << true
        [ eraser, requester ].compact.each { it.join(30) || it.kill }
      end
      assert_equal "closed", status
    end
  end

  {
    "a comment" => :comment_as_the_forgotten,
    "feedback" => :feedback_as_the_forgotten,
    "an evidence link" => :link_as_the_forgotten
  }.each do |label, write|
    context "a forget of the person asked and #{label} they write about the same person" do
      should "hold the write behind the erase's lock, then refuse it, and commit the erase" do
        eraser, writer = with_the_erase_paused_at_its_closes { send(write) }

        assert eraser
        assert_equal :refused, writer
        assert_equal "closed", status
      end

      should "refuse the write that waits for an erase with no request to close" do
        cancel
        forgot, writer = in_order(forget, -> { send(write) })

        assert forgot
        assert_equal :refused, writer
      end
    end
  end

  context "a forget of the person asked and a write about them by the person whose stream the erase closes a request on" do
    should "hold the write behind the erase, then refuse it, with no deadlock" do
      eraser, writer = with_the_erase_paused_at_its_closes do
        store do
          @handler.post_comment(@asked.id, @framework_id, SecureRandom.uuid_v7, commentable_type: PersonDevelopmentComment::ASSESSMENT_CELL,
            body: "Thanks for the help", author_id: @assessee.id, capability_stable_id: @capability, level_ordinal: 3)
        end
      end

      assert eraser
      assert_equal :refused, writer
      assert_equal "this person has been forgotten", @refusal
      assert_equal "closed", status
    end
  end

  private

  # Starts the erase and holds it after it has the forgotten person's row,
  # before it closes their requests on the subject's stream, until `write`
  # waits on a lock.
  def with_the_erase_paused_at_its_closes(&write)
    locked = Queue.new
    go = Queue.new
    sync = PersonDevelopment::SyncHandlers::ForgottenRequesteeSync
    closes_after_go = sync.method(:close_requests_to)
    pause = lambda do |person_id|
      locked << true
      go.pop(timeout: 30)
      closes_after_go.call(person_id)
    end

    sync.stub(:close_requests_to, pause) do
      eraser = Thread.new { on_another_connection { forget.call } }
      locked.pop(timeout: 15) or flunk "the erase never reached its closes"
      pids = Queue.new
      writer = Thread.new { on_another_connection { |connection| pids << backend_pid(connection); write.call } }
      wait_until_blocked(pids, writer)
      go << true
      return [ eraser.value, writer.value ]
    ensure
      go << true
      [ eraser, writer ].compact.each { it.join(30) || it.kill }
    end
  end

  def comment_as_the_forgotten
    store do
      @handler.post_comment(@assessee.id, @framework_id, SecureRandom.uuid_v7, commentable_type: PersonDevelopmentComment::ASSESSMENT_CELL,
        body: "Nice work", author_id: @asked.id, capability_stable_id: @capability, level_ordinal: 3)
    end
  end

  def feedback_as_the_forgotten
    store do
      @handler.record_evidence(@assessee.id, @framework_id, SecureRandom.uuid_v7, capability_stable_id: @capability,
        level_ordinal: 3, source: "peer", evidence_type: "peer_feedback", content: "Shipped it", author_id: @asked.id,
        valence: "demonstrated")
    end
  end

  def link_as_the_forgotten
    evidence_id = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      @handler.record_evidence(@assessee.id, @framework_id, evidence_id, capability_stable_id: @capability,
        level_ordinal: 3, source: "self", evidence_type: "impact", content: "Shipped it", author_id: @assessee.id,
        valence: "demonstrated")
    end
    store do
      @handler.add_evidence_link(@assessee.id, @framework_id, evidence_id, capability_stable_id: SecureRandom.uuid_v7,
        level_ordinal: 2, linked_by_id: @asked.id, valence: "demonstrated")
    end
  end

  def ask_as_the_forgotten
    @new_request_id = SecureRandom.uuid_v7
    other = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    store do
      @handler.request_evidence(@assessee.id, @framework_id, @new_request_id, requested_by_id: @asked.id,
        requestee_person_id: other.id, capability_stable_id: @capability, level_ordinal: 3, message: "What did you see?")
    end
  end

  def ask_again
    @new_request_id = SecureRandom.uuid_v7
    store do
      @handler.request_evidence(@assessee.id, @framework_id, @new_request_id, requested_by_id: @assessee.id,
        requestee_person_id: @asked.id, capability_stable_id: @capability, level_ordinal: 3, message: "And the follow-up?")
    end
  end

  def respond
    store do
      @handler.record_evidence_for_request(@assessee.id, @framework_id, @request_id, SecureRandom.uuid_v7,
        responded_by_id: @asked.id, capability_stable_id: @capability, level_ordinal: 3, source: "peer",
        evidence_type: "peer_feedback", content: "Shipped it", author_id: @asked.id, valence: "demonstrated")
    end
  end

  def decline = store { @handler.decline_evidence_request(@assessee.id, @framework_id, @request_id, declined_by_id: @asked.id) }

  def cancel = store { @handler.cancel_evidence_request(@assessee.id, @framework_id, @request_id, cancelled_by_id: @assessee.id) }

  def store
    ActsAsTenant.with_tenant(@tenant) { yield }
    :stored
  rescue PersonDevelopment::Aggregate::CommandError => e
    @refusal = e.message
    :refused
  rescue RubyEventStore::WrongExpectedEventVersion
    :conflict
  rescue ActiveRecord::Deadlocked
    :deadlocked
  end

  def forget
    lambda do
      admin = ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by!(role: "admin", person_id: nil) }
      requested_by = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
      OrgGraph::Forgetting.new(@tenant, hris: nil).forget(@asked.id, requested_by:, on: TODAY)
    end
  end

  def status(request_id = @request_id) = ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.find(request_id).status }

  def closes
    stream = ActsAsTenant.with_tenant(@tenant) { EventStreamNaming.person_development_stream(@assessee.id, @framework_id) }
    Rails.configuration.event_store.read.stream(stream).of_type(PersonDevelopment::Events::EvidenceRequestClosed).to_a
  end

  # Runs `first` on its own connection to its commit point and holds it there
  # while `second` starts on another, until `second` waits on a lock. Then
  # commits `first` and returns both results.
  def in_order(first_write, second_write)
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
    wait_until_blocked(pids, follower)
    finish << true
    [ holder.value, follower.value ]
  ensure
    finish << true
    [ holder, follower ].compact.each { it.join(30) || it.kill }
  end

  def backend_pid(connection) = connection.select_value("SELECT pg_backend_pid()")

  def wait_until_blocked(pids, worker, within: 15)
    pid = pids.pop(timeout: within) or flunk "the worker never reported its connection"
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    blocked = Person.sanitize_sql_array([ "SELECT 1 FROM pg_locks WHERE pid = ? AND NOT granted", pid ])
    until Person.uncached { Person.connection.select_value(blocked) }
      flunk "the worker finished without waiting" unless worker.alive?
      flunk "the worker never waited for a lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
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
