# frozen_string_literal: true

require "test_helper"

# How the level mirror groups a unit's writes: a large unit's people in
# batches, and an unchanged unit in no group at all. Each group commits for
# real, so the test runs outside a transaction of its own.
class Hris::LevelMirrorBatchTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  Reading = Struct.new(:values) do
    def field_value(field_id, kind:) = values.fetch(field_id, Hris::FieldValue.withheld)
  end

  module WatchEachPerson
    private

    def write_membership(change)
      watch = Thread.current.thread_variable_get(:watch_people) or return super
      raise ActiveRecord::Deadlocked, "deadlock detected" if watch[:fail_on] == change[:person].id

      super.tap do
        connection = ActiveRecord::Base.connection
        connection.execute("SELECT pg_stat_clear_snapshot()")
        watch[:overflowed] << connection.select_value(<<~SQL)
          SELECT s.subxact_overflowed FROM pg_stat_get_backend_idset() b, LATERAL pg_stat_get_backend_subxact(b) s
          WHERE pg_stat_get_backend_pid(b) = pg_backend_pid()
        SQL
        watch[:moments] << ActiveRecord::Base.connection.select_value("SELECT txid_current()")
      end
    end
  end
  Hris::LevelMirror.prepend(WatchEachPerson)

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(@tenant) do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      @team = SecureRandom.uuid_v7
      structure.claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      structure.define_taxonomy([ { level_id: @team, name: "Team" } ], effective_on: "2026-01-01")
      structure.set_level_provider(@team, "hibob", field: "work.department", effective_on: "2026-01-01")
      @staff = Array.new(45) do |index|
        create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-#{index}").tap do |person|
          people.record_person(person.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
        end
      end
    end
    @watch = { overflowed: [], moments: [] }
  end

  teardown do
    Thread.current.thread_variable_set(:watch_people, nil)
    purge(@tenant)
  end

  should "write a unit's 45 joiners in three groups that never overflow Postgres's subtransaction cache" do
    result = mirror

    assert_empty result[:errors]
    assert_equal 45, held.size
    assert_equal [ 20, 20, 5 ], @watch[:moments].chunk_while { _1 == _2 }.map(&:size)
    assert_equal [ false ], @watch[:overflowed].uniq
  end

  should "keep the batches either side of one that fails" do
    @watch[:fail_on] = @staff[25].id
    result = mirror

    assert_equal [ { unit_id: held_unit_id, error: "This unit's people could not be written" } ], result[:errors]
    assert_equal (@staff.first(20) + @staff.last(5)).map(&:id).sort, held.sort
  end

  should "take no structure lock for a unit with nothing to write, and take it to rename one" do
    @staff = @staff.first(2)
    mirror

    with_structure_held do
      assert_empty mirror[:errors]
      assert_match(/lock timeout/, mirror(name: "Ledger")[:errors].sole[:error])
    end
  end

  private

  # Another connection holds the structure lock exclusively, and the mirror
  # waits at most a second for it.
  def with_structure_held
    held, release = Queue.new, Queue.new
    holder = in_thread do
      OrgGraph::Repository.new.lock_structure
      held << true
      release.pop(timeout: 15)
    end
    held.pop(timeout: 15) or flunk("the structure was never held: #{holder.join(1)&.value.inspect}")
    ActiveRecord::Base.connection.execute("SET lock_timeout = '1s'")
    yield
  ensure
    ActiveRecord::Base.connection.execute("RESET lock_timeout")
    release << true
    holder&.join(15)
  end

  def mirror(name: "Payments")
    Thread.current.thread_variable_set(:watch_people, @watch)
    ActsAsTenant.with_tenant(@tenant) do
      catalogue = [ Hris::Field.new(id: "work.department", name: "Department", kind: :list, values: [ Hris::Field::Value.new(id: "t1", name:) ]) ]
      readings = @staff.to_h { [ it, Reading.new({ "work.department" => Hris::FieldValue.new(state: :value, id: "t1", label: "t1") }) ] }
      adapter = Hris::Hibob::Adapter.new(@tenant)
      result = { errors: [], split_units: [], units_in_structures: [], org_graph_events: 0 }
      writing = ->(**options, &write) { adapter.send(:writing_as_began, **options, &write) }
      Hris::LevelMirror.new(provider: "hibob", catalogue:, readings:, result:, today: Date.new(2026, 11, 13), writing:).call
      result
    end
  end

  def held = ActsAsTenant.with_tenant(@tenant) { OrgMembership.where(person_id: @staff.map(&:id)).pluck(:person_id) }

  def held_unit_id = ActsAsTenant.with_tenant(@tenant) { OrgUnit.find_by!(level_id: @team).id }
end
