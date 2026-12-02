# frozen_string_literal: true

require "test_helper"
require_relative "../../support/stranded_membership"

# Closing a membership left open in a retired unit, raced on two connections
# against an editor ending the same one.
class OrgGraph::StrandedMembershipsLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace
  include StrandedMembership

  self.use_transactional_tests = false

  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    without_the_retire_handler do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM).retire_unit(@org[:platform], effective_on: "2026-06-30")
      end
    end
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make the task wait for an editor ending the membership, then leave it be" do
    editor, task = race(first: -> { end_adas }, second: -> { OrgGraph::StrandedMemberships.new(@tenant).close! })

    assert_equal [ :committed, :committed ], [ editor, task ]
    assert_equal 1, adas_ends.size
  end

  should "make an editor wait for the task ending the membership, then refuse to end it again" do
    task, editor = race(first: -> { OrgGraph::StrandedMemberships.new(@tenant).close! }, second: -> { end_adas })

    assert_equal :committed, task
    assert_equal "Not a member of this unit", editor
    assert_equal 1, adas_ends.size
  end

  should "close each membership in a transaction of its own, freeing the structure between two, as the task runs it" do
    stranded = OrgGraph::StrandedMemberships.new(@tenant)
    seen = []
    probe = method(:structure_free_elsewhere?)
    stranded.singleton_class.prepend(Module.new do
      define_method(:close_one) do |*args|
        seen << [ ActiveRecord::Base.connection.transaction_open?, probe.call ]
        super(*args)
      end
    end)

    AuditMetadata.with(acting_via: :system) { AuditMetadata.wrap_event_store { stranded.close! } }

    assert_equal [ [ false, true ], [ false, true ] ], seen
  end

  private

  def end_adas
    OrgGraph::CommandHandler.new(actor: SYSTEM).end_membership(@org[:ada].id, @org[:platform], provider: "espalia", effective_on: "2026-06-30")
  end

  def adas_ends
    ActiveRecord::Base.uncached do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[:ada].id, tenant: @tenant))
                                      .of_type([ OrgGraph::Events::MembershipEnded ]).to_a
    end
  end

  # Tries the lock a structure write takes, on another connection, under the
  # key the repository gives the stream.
  def structure_free_elsewhere?
    key = ActiveRecord::Base.sanitize_sql_array([ "hashtextextended(?, 0)", EventStreamNaming.org_structure_stream(tenant: @tenant) ])
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.select_value("SELECT pg_try_advisory_lock(#{key})").tap { connection.select_value("SELECT pg_advisory_unlock(#{key})") if it }
      end
    end.value
  end
end
