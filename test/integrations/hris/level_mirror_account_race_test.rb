# frozen_string_literal: true

require "test_helper"

# A sync's mirror and a save of another HRIS account at once. The mirror
# runs outside any outer transaction, as a sync runs it, so each unit's
# people are written in a transaction of their own.
class Hris::LevelMirrorAccountRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  Reading = Struct.new(:values) do
    def field_value(field_id, kind:) = values.fetch(field_id, Hris::FieldValue.withheld)
  end

  module PauseAfterFirstPerson
    private

    def write_membership(change)
      super.tap { TwoConnectionRace::Midway.reached!(:first_person_written) }
    end
  end
  Hris::LevelMirror.prepend(PauseAfterFirstPerson)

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
      @staff = Array.new(3) do |index|
        create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-#{index}").tap do |person|
          people.record_person(person.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
        end
      end
    end
  end

  teardown { purge(@tenant) unless @writers_unconfirmed }

  should "hold a save of another account until a unit's people are written, then write no more" do
    @writers_unconfirmed = true
    reached, resume = Queue.new, Queue.new
    mirror = mirroring(midway: [ :first_person_written, reached, resume ])
    reached.pop(timeout: 15) or flunk("the mirror never wrote its first person: #{mirror.join(1)&.value.inspect}")
    save = in_thread { Tenant.find(@tenant.id).update_hris!(api_token: "another-account-token") }
    wait_until_blocked(save, behind: mirror.thread_variable_get(:backend_pid))
    resume << true
    outcomes = [ mirror, save ].map { |thread| thread.join(15) ? thread.value : flunk("a write never finished") }

    assert_equal %i[committed committed], outcomes
    ActsAsTenant.with_tenant(@tenant) do
      held = OrgMembership.where(person_id: @staff.map(&:id)).joins(:unit).group("org_units.level_id").count
      assert_equal({ @division => 3 }, held)
    end
  ensure
    resume << true
    @writers_unconfirmed = false if [ mirror, save ].compact.map { stopped?(it) }.all?
  end

  private

  def mirroring(midway:)
    began = Tenant.find(@tenant.id)
    catalogue = [ list_field("work.division", "Division", %w[d1 Product]), list_field("work.department", "Department", %w[t1 Payments]) ]
    readings = @staff.to_h { [ it, reading("work.division" => "d1", "work.department" => "t1") ] }
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        Thread.current.thread_variable_set(:backend_pid, connection.select_value("SELECT pg_backend_pid()"))
        Thread.current.thread_variable_set(:midway, midway)
        ActsAsTenant.with_tenant(began) do
          adapter = Hris::Hibob::Adapter.new(began)
          result = { errors: [], split_units: [], units_in_structures: [], org_graph_events: 0 }
          Hris::LevelMirror.new(provider: "hibob", catalogue:, readings:, result:, today: Date.new(2026, 11, 13),
                                writing: ->(**options, &write) { adapter.send(:writing_as_began, **options, &write) }).call
          raise "the mirror refused: #{result[:errors].inspect}" if result[:errors].any?
        end
      end
      :committed
    rescue RuntimeError => e
      e.message
    end
  end

  def reading(values)
    Reading.new(values.transform_values { Hris::FieldValue.new(state: :value, id: it, label: it) })
  end

  def list_field(id, name, *items)
    Hris::Field.new(id:, name:, kind: :list, values: items.map { |item_id, label| Hris::Field::Value.new(id: item_id, name: label) })
  end
end
