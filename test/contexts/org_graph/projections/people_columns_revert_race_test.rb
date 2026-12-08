# frozen_string_literal: true

require "test_helper"

# A revert that lands while a rebuild folds the people columns, on two
# connections, so each commits what the other then reads.
class OrgGraph::Projections::PeopleColumnsRevertRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  PROVENANCE = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  module PauseAfterEachWrite
    private

    def rewrite(...)
      ActiveRecord::Base.transaction { super.tap { TwoConnectionRace::Midway.reached!(:person_written) } }
    end
  end
  OrgGraph::Projections::PeopleColumns.prepend(PauseAfterEachWrite)

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    ActsAsTenant.with_tenant(@tenant) do
      @people = create_list(:person, 3, tenant: @tenant).sort_by(&:id)
      @people.each { handler.record_person(it.id, **PROVENANCE, employment_status: "employed", title: "Designer") }
      Person.where(id: @people.map(&:id)).update_all(job_title: "Synced")
    end
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "stop the rebuild at the next person once a revert waiting on the one it writes commits" do
    rebuild, revert = rebuild_racing_a_revert

    assert_equal [ :committed, :committed ], [ rebuild, revert ]
    assert_not @tenant.reload.org_graph_people_projected?
    assert_equal %w[Designer Synced Synced], ActsAsTenant.with_tenant(@tenant) { @people.map { it.reload.job_title } }
  end

  private

  def rebuild_racing_a_revert
    @writers_unconfirmed = true
    reached, resume = Queue.new, Queue.new
    rebuild = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Thread.current.thread_variable_set(:backend_pid, connection.select_value("SELECT pg_backend_pid()"))
        Thread.current.thread_variable_set(:midway, [ :person_written, reached, resume ])
        OrgGraph::Projections::PeopleColumns.reset!(tenant: @tenant)
      end
      :committed
    end
    reached.pop(timeout: 15) or flunk("the rebuild never wrote anyone: #{rebuild.join(1)&.value.inspect}")
    revert = in_thread { OrgGraph::PeopleCutover.new(Tenant.find(@tenant.id)).revert! }
    wait_until_blocked(revert, behind: rebuild.thread_variable_get(:backend_pid))
    resume << true
    [ rebuild, revert ].map { |thread| thread.join(15) ? thread.value : flunk("a write never finished") }
  ensure
    resume << true
    @writers_unconfirmed = false if [ rebuild, revert ].compact.map { stopped?(it) }.all?
  end
end
