# frozen_string_literal: true

require "test_helper"

class OrgGraph::StructureCacheTest < ActiveSupport::TestCase
  include OrgGraphFixture

  STRUCTURE_EVENTS = %w[
    TaxonomyDefined LevelProviderSet FactProviderSet UnitCreated UnitKindChanged UnitOwnerAdded UnitOwnerRemoved
    UnitRenamed UnitMoved UnitRetired UnitHandedOver UnitSucceeded
  ].map { "OrgGraph::Events::#{it}".constantize }.freeze

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @event_store = Rails.configuration.event_store
    @cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 8, max_entry_bytes: 16.megabytes)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  context "a load from an entry" do
    should "equal a full replay after every kind of event, applied a few at a time" do
      crew, guild, spare, succession = Array.new(4) { SecureRandom.uuid_v7 }
      steps = [
        -> { structure.rename_unit(@org[:payments], "Payments Core", effective_on: "2026-02-01") },
        -> { structure.move_unit(@org[:payments], @org[:platform], effective_on: "2026-02-02") },
        lambda do
          structure.add_unit_owner(@org[:platform], @org[:ada].id, effective_on: "2026-02-03")
          structure.remove_unit_owner(@org[:platform], @org[:ada].id, effective_on: "2026-02-04")
        end,
        -> { structure.set_fact_provider("cost_centre", "hibob", effective_on: "2026-02-05") },
        lambda do
          structure.add_level(crew, "Crew", parent_ids: [ @org[:team] ], effective_on: "2026-02-06")
          structure.change_unit_kind(@org[:payments], crew, effective_on: "2026-02-07")
        end,
        lambda do
          structure.create_unit(guild, "Guild", level_id: @org[:squad], parent_id: @org[:checkout], effective_on: "2026-02-08")
          structure.record_succession(succession, predecessor_ids: [ guild ], successor_ids: [ @org[:payments] ],
                                                  effective_on: "2026-02-09", retire_predecessors: true)
        end,
        lambda do
          structure.create_unit(spare, "Spare", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-02-10")
          structure.retire_unit(spare, effective_on: "2026-02-11")
        end,
        lambda do
          matches = { @org[:platform] => "team-1", @org[:checkout] => "team-2" }
          structure.hand_over_level(@org[:team], "hibob", field: "work.team", matches:, effective_on: "2026-03-01")
        end,
        -> { structure.hand_back_level(@org[:team], effective_on: "2026-03-02") }
      ]

      as_tenant do
        load_and_compare
        steps.each_with_index do |step, index|
          step.call
          @cache.stub(:replay, ->(*) { flunk "step #{index + 1} replayed in full" }) { load_and_compare }
          assert_equal stream_version, @cache.version_for(stream), "the entry moves on after step #{index + 1}"
        end
      end

      written = as_tenant { @event_store.read.stream(stream).map(&:class).uniq }
      assert_empty STRUCTURE_EVENTS - written, "every kind of structure event is applied from an entry"
    end

    should "leave the entry alone when the caller changes its copy or runs a dry run" do
      as_tenant do
        first = @cache.load(@event_store, stream)
        first.instance_variable_get(:@units).clear
        first.removal_refusal(@org[:squad])

        load_and_compare
      end
    end
  end

  context "the structure repository" do
    setup { @repository = OrgGraph::Repository.new(structure_cache: @cache) }

    should "store at the version it loaded, so the next load reads the new event" do
      as_tenant do
        @repository.load_structure
        @repository.with_structure { it.rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01") }

        assert_equal "Platform Core", @repository.load_structure.unit(@org[:platform]).name
        assert_equal stream_version, @cache.version_for(stream)
        load_and_compare
      end
    end

    should "still refuse a write that another landed before" do
      as_tenant do
        stale = @repository.load_structure
        structure.rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01")
        stale.rename_unit(@org[:checkout], "Checkout Core", effective_on: "2026-02-01")

        assert_raises(RubyEventStore::WrongExpectedEventVersion) do
          @event_store.with_metadata(tenant_id: @tenant.id) { AggregateRoot::Repository.new(@event_store).store(stale, stream) }
        end
      end
    end
  end

  context "the entries" do
    should "be one per tenant, so one tenant's change never reaches another" do
      other = create(:tenant)
      other_org = build_org_graph(other)
      as_tenant { @cache.load(@event_store, stream) }
      ActsAsTenant.with_tenant(other) { @cache.load(@event_store, EventStreamNaming.org_structure_stream) }

      as_tenant { structure.rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01") }

      ActsAsTenant.with_tenant(other) do
        assert_equal "Platform", @cache.load(@event_store, EventStreamNaming.org_structure_stream).unit(other_org[:platform]).name
      end
      as_tenant { assert_equal "Platform Core", @cache.load(@event_store, stream).unit(@org[:platform]).name }
    end

    should "be replaced only by one strictly newer" do
      as_tenant do
        @cache.load(@event_store, stream)
        older = full_replay
        older.version = older.version - 1

        @cache.send(:keep, stream, older, SecureRandom.uuid)

        assert_equal stream_version, @cache.version_for(stream)
      end
    end

    should "drop the least recently loaded tenant beyond the limit" do
      cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 1, max_entry_bytes: 16.megabytes)
      other = create(:tenant)
      build_org_graph(other)
      as_tenant { cache.load(@event_store, stream) }
      ActsAsTenant.with_tenant(other) { cache.load(@event_store, EventStreamNaming.org_structure_stream) }

      as_tenant { assert_nil cache.version_for(stream) }
    end
  end

  context "a full replay instead" do
    should "follow when the entry's event no longer sits at its position" do
      as_tenant do
        @cache.load(@event_store, stream)
        held = @cache.instance_variable_get(:@entries)[stream]
        @cache.instance_variable_get(:@entries)[stream] = held.with(version: held.version - 1)

        assert_no_reports { load_and_compare }
      end
    end

    should "follow, unreported, when the entry's event is gone" do
      as_tenant do
        @cache.load(@event_store, stream)
        held = @cache.instance_variable_get(:@entries)[stream]
        @cache.instance_variable_get(:@entries)[stream] = held.with(event_id: SecureRandom.uuid)

        assert_no_reports { load_and_compare }
      end
    end

    should "follow, reported, when loading from the entry fails" do
      as_tenant do
        @cache.load(@event_store, stream)
        structure.rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01")

        reported = []
        Rails.error.stub(:report, ->(error, **) { reported << error }) do
          Marshal.stub(:load, ->(*) { raise TypeError, "unreadable" }) { load_and_compare }
        end

        assert_equal [ TypeError ], reported.map(&:class)
      end
    end

    should "report the entry's fault even when the replay that follows fails the same way" do
      as_tenant do
        @cache.load(@event_store, stream)
        # A caller may turn the replay's RuntimeError into a refusal and report nothing.
        broken = ->(*) { raise "Unit not found" }

        reported = []
        Rails.error.stub(:report, ->(error, **) { reported << error }) do
          Marshal.stub(:load, broken) do
            @cache.stub(:replay, broken) { assert_raises(RuntimeError) { @cache.load(@event_store, stream) } }
          end
        end

        assert_equal [ RuntimeError ], reported.map(&:class)
      end
    end

    should "not follow a database error, which reaches the caller" do
      as_tenant do
        @cache.load(@event_store, stream)

        @event_store.stub(:position_in_stream, ->(*) { raise ActiveRecord::QueryCanceled, "canceling statement" }) do
          @cache.stub(:replay, ->(*) { flunk "replayed over a database error" }) do
            assert_raises(ActiveRecord::QueryCanceled) { @cache.load(@event_store, stream) }
          end
        end
      end
    end

    should "be every load, reported, when the aggregate can't be dumped" do
      as_tenant do
        reported = []
        loaded = Rails.error.stub(:report, ->(error, **) { reported << error }) do
          Marshal.stub(:dump, ->(*) { raise TypeError, "no _dump_data is defined for class Proc" }) { @cache.load(@event_store, stream) }
        end

        assert_equal state(full_replay), state(loaded)
        assert_nil @cache.version_for(stream)
        assert_equal [ TypeError ], reported.map(&:class)
      end
    end

    should "not dump again, nor report again, an aggregate it couldn't dump until its stream moves" do
      as_tenant do
        dumps = 0
        reported = []
        unkept = lambda do |*|
          dumps += 1
          raise TypeError, "no _dump_data is defined for class Proc"
        end
        unkept_loads = lambda do |count|
          Rails.error.stub(:report, ->(error, **) { reported << error }) do
            Marshal.stub(:dump, unkept) { count.times { load_and_compare } }
          end
        end

        unkept_loads.call(3)
        assert_equal [ 1, 1 ], [ dumps, reported.size ], "one dump and one report while the stream stays still"

        structure.rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01")
        unkept_loads.call(2)

        assert_equal [ 2, 2 ], [ dumps, reported.size ], "the stream moved, so the next load dumps again"
        assert_nil @cache.version_for(stream)
      end
    end

    should "not dump again an aggregate over the size limit until its stream moves" do
      cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 8, max_entry_bytes: 1.kilobyte)
      as_tenant do
        dumps = 0
        original = Marshal.method(:dump)
        counted = lambda do |value|
          dumps += 1
          original.call(value)
        end
        Marshal.stub(:dump, counted) { 2.times { cache.load(@event_store, stream) } }
        assert_equal 1, dumps

        structure.rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01")
        Marshal.stub(:dump, counted) { assert_equal "Platform Core", cache.load(@event_store, stream).unit(@org[:platform]).name }

        assert_equal 2, dumps
        assert_nil cache.version_for(stream)
      end
    end

    should "dump again at a version it couldn't keep once a rolled-back write is replaced" do
      cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 8, max_entry_bytes: 16.megabytes)
      as_tenant do
        ActiveRecord::Base.transaction do
          structure.rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01")
          Marshal.stub(:dump, ->(*) { raise TypeError, "no _dump_data is defined for class Proc" }) do
            Rails.error.stub(:report, ->(*, **) { }) { cache.load(@event_store, stream) }
          end
          raise ActiveRecord::Rollback
        end

        structure.rename_unit(@org[:checkout], "Checkout Core", effective_on: "2026-02-01")
        cache.load(@event_store, stream)

        assert_equal stream_version, cache.version_for(stream)
      end
    end

    should "remember no more streams it couldn't keep than it keeps entries" do
      cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 1, max_entry_bytes: 1.kilobyte)
      other = create(:tenant)
      build_org_graph(other)
      as_tenant { cache.load(@event_store, stream) }
      ActsAsTenant.with_tenant(other) { cache.load(@event_store, EventStreamNaming.org_structure_stream) }

      assert_equal 1, cache.instance_variable_get(:@unkept).size, "remembers no more streams than it keeps entries"
    end

    should "be every load when the aggregate is over the size limit" do
      cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 8, max_entry_bytes: 1.kilobyte)
      as_tenant do
        assert_equal state(full_replay), state(cache.load(@event_store, stream))
        assert_nil cache.version_for(stream)
      end
    end

    should "be every load when the cache is off" do
      cache = OrgGraph::StructureCache.new(enabled: false, max_tenants: 8, max_entry_bytes: 16.megabytes)
      as_tenant do
        loaded = cache.load(@event_store, stream)

        assert_equal state(full_replay), state(loaded)
        assert_equal stream_version, loaded.version
        assert_nil cache.version_for(stream)
      end
    end

    should "be the first load of an empty stream, which keeps nothing" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        loaded = @cache.load(@event_store, EventStreamNaming.org_structure_stream)

        assert_equal(-1, loaded.version)
        assert_nil @cache.version_for(EventStreamNaming.org_structure_stream)
      end
    end
  end

  should "dump an aggregate built through every kind of event, with every part of its state filled" do
    crew, lane, stage, spare, succession, draft, bay_unit, bay = Array.new(8) { SecureRandom.uuid_v7 }
    as_tenant do
      structure.set_fact_provider("cost_centre", "hibob", fields: { "cost_centre" => "work.costCentre" }, effective_on: "2026-02-01")
      structure.add_level(crew, "Crew", parent_ids: [ @org[:team] ], effective_on: "2026-02-02")
      structure.set_kind_parents(@org[:squad], parent_ids: [ @org[:team], crew ], top: false, effective_on: "2026-02-03")
      structure.rename_unit(@org[:payments], "Payments Core", effective_on: "2026-02-04")
      structure.move_unit(@org[:payments], @org[:platform], effective_on: "2026-02-05")
      structure.add_unit_owner(@org[:platform], @org[:ada].id, effective_on: "2026-02-06")
      structure.remove_unit_owner(@org[:platform], @org[:ada].id, effective_on: "2026-02-07")
      structure.change_unit_kind(@org[:payments], crew, effective_on: "2026-02-08")
      retyped = @event_store.read.stream(stream).of_type(OrgGraph::Events::UnitKindChanged).last
      structure.change_unit_kind(@org[:payments], @org[:squad], effective_on: "2026-02-08", changed_back_id: retyped.event_id)
      structure.change_unit_kind(@org[:payments], crew, effective_on: "2026-02-08")
      lanes = [ { level_id: lane, name: "Lane", parent_level_ids: [], top: true } ]
      directly { it.declare_structure(@org[:checkout], levels: lanes, conversion: {}, effective_on: "2026-02-09") }
      directly { it.withdraw_structure(@org[:checkout], conversion: {}, effective_on: "2026-02-10") }
      stages = [ { level_id: stage, name: "Stage", parent_level_ids: [], top: true } ]
      directly { it.declare_structure(@org[:checkout], levels: stages, conversion: {}, effective_on: "2026-02-10") }
      structure.create_unit(spare, "Spare", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-02-11")
      structure.retire_unit(spare, effective_on: "2026-02-12")
      retirement = @event_store.read.stream(stream).of_type(OrgGraph::Events::UnitRetired).last
      directly { it.change_retirement_back(spare, changed_back_id: retirement.event_id, effective_on: "2026-02-12") }
      structure.record_succession(succession, predecessor_ids: [ spare ], successor_ids: [ @org[:payments] ],
                                              effective_on: "2026-02-13", retire_predecessors: true)
      structure.create_unit(draft, "Draft", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-02-14")
      created = @event_store.read.stream(stream).of_type(OrgGraph::Events::UnitCreated).last
      structure.retire_unit(draft, effective_on: "2026-02-14", changed_back_id: created.event_id)
      structure.create_unit(bay_unit, "Bays", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-02-15")
      bays = [ { level_id: bay, name: "Bay", parent_level_ids: [], top: true } ]
      directly { it.declare_structure(bay_unit, levels: bays, conversion: {}, effective_on: "2026-02-15") }
      structure.retire_unit(bay_unit, effective_on: "2026-02-16")
      retirement = @event_store.read.stream(stream).of_type(OrgGraph::Events::UnitRetired).last
      withdrawal = @event_store.read.stream(stream).of_type(OrgGraph::Events::TaxonomyDefined).last
      directly { it.add_level(bay, "Bay", effective_on: "2026-02-17", structure_unit_id: @org[:checkout]) }
      directly { it.remove_level(bay, effective_on: "2026-02-18", structure_unit_id: @org[:checkout]) }
      directly do
        it.change_retirement_back(bay_unit, changed_back_id: retirement.event_id, effective_on: "2026-02-16", levels: bays,
                                            withdrawal_id: withdrawal.event_id, held_kinds: { bay => :new_id })
      end
      matches = { @org[:platform] => "team-1", @org[:checkout] => "team-2" }
      structure.hand_over_level(@org[:team], "hibob", field: "work.team", matches:, effective_on: "2026-03-01")
    end

    written = as_tenant { @event_store.read.stream(stream).map(&:class).uniq }
    assert_empty applied_events - written, "every kind of event the aggregate applies is written"

    built = as_tenant { full_replay }
    built.taxonomy # memoized on first read, as a caller of a load would
    empty = (built.instance_variables - [ :@unpublished_events ]).select { built.instance_variable_get(it).blank? }
    assert_empty empty, "every part of the aggregate's state is filled, so the dump covers it"

    loaded = Marshal.load(Marshal.dump(built)) # rubocop:disable Security/MarshalLoad -- bytes this test dumped
    loaded.version = built.version
    assert_equal state(built), state(loaded)
  end

  should "keep only structure events that carry nothing a person can ask to forget" do
    applied_events.each do |event_class|
      fields = event_class.respond_to?(:shreddable_fields) ? event_class.shreddable_fields : {}
      assert_empty fields, "#{event_class} declares shreddable fields, which a kept entry would outlive"
    end
  end

  should "be one cache for the process, however many threads ask for it first" do
    held = OrgGraph::StructureCache.instance_variable_get(:@instance)
    OrgGraph::StructureCache.instance_variable_set(:@instance, nil)
    built = OrgGraph::StructureCache.method(:new)
    slow = lambda do |**options|
      sleep 0.05
      built.call(**options)
    end

    caches = OrgGraph::StructureCache.stub(:new, slow) do
      Array.new(4) { Thread.new { OrgGraph::StructureCache.instance } }.map(&:value)
    end

    assert_equal 1, caches.uniq(&:object_id).size
  ensure
    OrgGraph::StructureCache.instance_variable_set(:@instance, held)
  end

  should "be on by default and off when the environment says so at boot" do
    assert_equal "true", booted_with(nil)
    assert_equal "false", booted_with("off")
  end

  private

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  # For the changes only a person may make, which the system actor is refused.
  def directly(&) = OrgGraph::Repository.new.with_structure(&)

  def stream = EventStreamNaming.org_structure_stream

  def applied_events = OrgGraph::StructureAggregate.on_methods.keys.map(&:constantize)

  def stream_version = @event_store.read.stream(stream).count - 1

  def full_replay = AggregateRoot::Repository.new(@event_store).load(OrgGraph::StructureAggregate.new, stream)

  def load_and_compare
    loaded = @cache.load(@event_store, stream)
    expected = full_replay

    assert_equal expected.version, loaded.version
    assert_empty loaded.unpublished_events.to_a
    assert_equal state(expected), state(loaded)
  end

  def booted_with(switch)
    env = { "RAILS_ENV" => "test", "ORG_GRAPH_STRUCTURE_CACHE" => switch }
    script = "print Rails.configuration.x.org_graph_structure_cache[:enabled]"
    output = IO.popen(env, [ Rails.root.join("bin/rails").to_s, "runner", script ], chdir: Rails.root, err: File::NULL, &:read)
    assert_predicate $CHILD_STATUS, :success?
    output
  end

  def assert_no_reports(&)
    Rails.error.stub(:report, ->(error, **) { flunk "reported #{error.class}" }, &)
  end

  # Every instance variable, all the way down, without object ids.
  def state(value)
    case value
    when Hash then value.to_h { |key, item| [ state(key), state(item) ] }
    when Array then value.map { state(it) }
    when Struct, Data then [ value.class.name, state(value.to_h) ]
    when String, Symbol, Numeric, Date, Time, true, false, nil then value
    else [ value.class.name, value.instance_variables.sort.to_h { [ it, state(value.instance_variable_get(it)) ] } ]
    end
  end
end
