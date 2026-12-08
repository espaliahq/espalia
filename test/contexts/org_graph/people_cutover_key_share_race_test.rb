# frozen_string_literal: true

require "test_helper"

# A cut-over racing a transaction that holds the tenant's row for key share,
# as any insert of a row referencing the tenant does, and then asks for the
# structure's lock. Each runs on its own connection.
class OrgGraph::PeopleCutoverKeyShareRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  module PauseOnceStructureHeld
    private

    def lock_structure
      super.tap { TwoConnectionRace::Midway.reached!(:structure_held) }
    end
  end
  OrgGraph::PeopleCutover.prepend(PauseOnceStructureHeld)

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, job_title: "Engineer") }
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "cut over while a transaction holding the tenant's row for key share waits on the structure" do
    inserter, cutover = cut_over_past_a_key_share

    assert_equal [ :committed, :committed ], [ inserter, cutover ]
    assert_predicate @tenant.reload, :org_graph_people_projected?
  end

  private

  def cut_over_past_a_key_share
    @writers_unconfirmed = true
    shared, ask_structure, reached, resume = Queue.new, Queue.new, Queue.new, Queue.new
    inserter = writer do
      Tenant.where(id: @tenant.id).lock("FOR KEY SHARE").pick(:id)
      shared << true
      ask_structure.pop
      OrgGraph::Repository.new.lock_structure(shared: true)
    end
    shared.pop(timeout: 15) or flunk("the inserter never held the row: #{inserter.join(1)&.value.inspect}")
    cutover = writer(midway: [ :structure_held, reached, resume ]) { OrgGraph::PeopleCutover.new(Tenant.find(@tenant.id)).run(apply: true) }
    reached.pop(timeout: 15) or flunk("the cut-over never held the structure: #{cutover.join(1)&.value.inspect}")
    ask_structure << true
    wait_until_blocked(inserter, behind: cutover.thread_variable_get(:backend_pid))
    resume << true
    [ inserter, cutover ].map { |thread| thread.join(15) ? thread.value : flunk("a write never finished") }
  ensure
    ask_structure << true
    resume << true
    @writers_unconfirmed = false if [ inserter, cutover ].compact.map { stopped?(it) }.all?
  end

  def writer(midway: nil, &work)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Thread.current.thread_variable_set(:backend_pid, connection.select_value("SELECT pg_backend_pid()"))
        Thread.current.thread_variable_set(:midway, midway)
        ActsAsTenant.with_tenant(@tenant) { connection.transaction(&work) }
      end
      :committed
    rescue StandardError => e
      "#{e.class}: #{e.message.lines.first}"
    end
  end
end
