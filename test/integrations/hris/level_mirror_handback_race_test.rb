# frozen_string_literal: true

require "test_helper"

# A sync's mirror reading a new parent for a unit and a handback of the
# unit's level at once, on two connections. Whichever comes first, no
# proposal is left for the level handed back.
class Hris::LevelMirrorHandbackRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  TODAY = Date.new(2026, 11, 13)

  Reading = Struct.new(:values) do
    def field_value(field_id, kind:) = values.fetch(field_id, Hris::FieldValue.withheld)
  end

  module PauseInMirror
    private

    def store_reading(...)
      super.tap { TwoConnectionRace::Midway.reached!(:reading_stored) }
    end

    def in_group(**options, &)
      TwoConnectionRace::Midway.reached!(options[:level_id]) if options[:level_id]
      super
    end

    def mirror_rows(unit, ...)
      TwoConnectionRace::Midway.reached!(unit.level_id)
      super
    end
  end
  Hris::LevelMirror.prepend(PauseInMirror)

  module PauseInHandback
    def forget_parent_readings(...)
      super.tap { TwoConnectionRace::Midway.reached!(:readings_forgotten) }
    end
  end
  Hris::LevelMirror.singleton_class.prepend(PauseInHandback)

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(@tenant) do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      @division, @team = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      structure.claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      structure.define_taxonomy([ { level_id: @division, name: "Division" }, { level_id: @team, name: "Team" } ], effective_on: "2026-01-01")
      structure.set_level_provider(@division, "hibob", field: "work.division", effective_on: "2026-01-01")
      structure.set_level_provider(@team, "hibob", field: "work.department", effective_on: "2026-01-01")
      @person = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-0")
      people.record_person(@person.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
      mirror("d1")
      assert_not HrisUnitParentProposal.exists?
    end
  end

  teardown { purge(@tenant) unless @writers_unconfirmed }

  should "leave no proposal when the handback waits on a mirror that stored one" do
    outcomes = race_midway(first: -> { mirror("d2") }, second: -> { hand_back_team }, at: :reading_stored)

    assert_equal %i[committed committed], outcomes
    assert_handed_back_without_proposal
  end

  should "store no proposal when the level is handed back after the mirror read its units" do
    @writers_unconfirmed = true
    reached, resume = Queue.new, Queue.new
    mirroring = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        Thread.current.thread_variable_set(:midway, [ @team, reached, resume ])
        ActsAsTenant.with_tenant(Tenant.find(@tenant.id)) { mirror("d2", refusing: false) }
      end
      :committed
    end
    reached.pop(timeout: 15) or flunk("the mirror never reached the team's unit: #{mirroring.join(1)&.value.inspect}")
    handing_back = in_thread { hand_back_team }
    handing_back.join(15) or flunk("the handback never finished")
    resume << true
    outcomes = [ handing_back, mirroring ].map { |thread| thread.join(15) ? thread.value : flunk("a write never finished") }

    assert_equal %i[committed committed], outcomes
    assert_handed_back_without_proposal
  ensure
    resume << true
    @writers_unconfirmed = false if [ mirroring, handing_back ].compact.map { stopped?(it) }.all?
  end

  # A unit moved to a parent that already exists takes no group, so only the
  # shared structure lock keeps its reading out of a handback's moment.
  should "store no proposal when a handback holds the structure while the mirror stores a reading" do
    @writers_unconfirmed = true
    reached, resume = Queue.new, Queue.new
    other = ActsAsTenant.with_tenant(@tenant) do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1").tap do |person|
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).record_person(person.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
      end
    end
    ActsAsTenant.with_tenant(@tenant) { mirror_readings({ @person => %w[d1 t1], other => %w[d2 t2] }) }
    handing_back = in_thread do
      Thread.current.thread_variable_set(:midway, [ :readings_forgotten, reached, resume ])
      hand_back_team
      :committed
    end
    reached.pop(timeout: 15) or flunk("the handback never forgot the readings: #{handing_back.join(1)&.value.inspect}")
    mirroring = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Thread.current.thread_variable_set(:backend_pid, connection.select_value("SELECT pg_backend_pid()"))
        ActsAsTenant.with_tenant(Tenant.find(@tenant.id)) { mirror_readings({ @person => %w[d2 t1], other => %w[d2 t2] }, refusing: false) }
      end
      :committed
    end
    wait_until_blocked(mirroring, behind: handing_back.thread_variable_get(:backend_pid))
    resume << true
    outcomes = [ handing_back, mirroring ].map { |thread| thread.join(15) ? thread.value : flunk("a write never finished") }

    assert_equal %i[committed committed], outcomes
    assert_handed_back_without_proposal
  ensure
    resume << true
    @writers_unconfirmed = false if [ mirroring, handing_back ].compact.map { stopped?(it) }.all?
  end

  private

  def mirror_readings(readings, refusing: true)
    catalogue = [ list_field("work.division", "Division", %w[d1 Product], %w[d2 Platform]), list_field("work.department", "Department", %w[t1 Payments], %w[t2 Ledger]) ]
    result = { errors: [], split_units: [], units_in_structures: [], org_graph_events: 0 }
    readings = readings.transform_values { |(division, team)| reading("work.division" => division, "work.department" => team) }
    Hris::LevelMirror.new(provider: "hibob", catalogue:, readings:, result:, today: TODAY).call
    raise "the mirror refused: #{result[:errors].inspect}" if refusing && result[:errors].any?
  end

  def assert_handed_back_without_proposal
    ActsAsTenant.with_tenant(@tenant) do
      ActiveRecord::Base.connection.clear_query_cache
      assert_equal OrgGraph::StructureAggregate::ESPALIA, OrgTaxonomyLevel.find(@team).provider
      assert_not HrisUnitParentProposal.exists?
    end
  end

  def hand_back_team
    handover = Hris::LevelHandover.new(Tenant.find(@tenant.id), OrgTaxonomyLevel.find(@team), adapter: nil, today: TODAY)
    handover.hand_back!(fingerprint: handover.compare_handback.fingerprint, actor: OrgGraph::Authorization::SYSTEM)
  end

  def mirror(division, refusing: true)
    catalogue = [ list_field("work.division", "Division", %w[d1 Product], %w[d2 Platform]), list_field("work.department", "Department", %w[t1 Payments]) ]
    result = { errors: [], split_units: [], units_in_structures: [], org_graph_events: 0 }
    Hris::LevelMirror.new(provider: "hibob", catalogue:, readings: { @person => reading("work.division" => division, "work.department" => "t1") },
                          result:, today: TODAY).call
    raise "the mirror refused: #{result[:errors].inspect}" if refusing && result[:errors].any?
  end

  def reading(values)
    Reading.new(values.transform_values { Hris::FieldValue.new(state: :value, id: it, label: it) })
  end

  def list_field(id, name, *items)
    Hris::Field.new(id:, name:, kind: :list, values: items.map { |item_id, label| Hris::Field::Value.new(id: item_id, name: label) })
  end
end
