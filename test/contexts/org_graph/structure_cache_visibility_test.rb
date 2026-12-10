# frozen_string_literal: true

require "test_helper"

# A transaction's own load can keep an entry holding an event nobody else can
# see yet, and may never see. These commit what they read, so they run without
# transactional tests and purge the tenant afterwards.
class OrgGraph::StructureCacheVisibilityTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @cache = OrgGraph::StructureCache.new(enabled: true, max_tenants: 8, max_entry_bytes: 16.megabytes)
    ActsAsTenant.with_tenant(@tenant) { repository.load_structure }
  end

  teardown do
    ActsAsTenant.current_tenant = nil
    purge(@tenant)
  end

  should "never hand another transaction a write it hasn't committed" do
    written, rolled_back = Queue.new, Queue.new
    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActsAsTenant.with_tenant(@tenant) do
          ActiveRecord::Base.transaction do
            rename_platform
            written << repository.load_structure.unit(@org[:platform]).name
            rolled_back.pop(timeout: 15)
            raise ActiveRecord::Rollback
          end
        end
      end
    end

    committed = ActsAsTenant.with_tenant(@tenant) { full_replay.version }
    assert_equal "Platform Core", written.pop(timeout: 15), "the writer loads its own write"
    assert_equal committed + 1, cached_version, "and keeps it"
    assert_equal "Platform", in_another_thread { platform_name }
    rolled_back << true
    writer.join(15) or flunk "the writer never finished"

    assert_committed_structure
  end

  should "drop a write rolled back in the same thread, for that thread and any other" do
    ActsAsTenant.with_tenant(@tenant) do
      ActiveRecord::Base.transaction do
        rename_platform
        assert_equal "Platform Core", platform_name
        raise ActiveRecord::Rollback
      end
    end

    assert_equal "Platform", in_another_thread { platform_name }
    assert_committed_structure
  end

  should "keep a newer entry when a load in an older snapshot can't see it" do
    snapshot_taken, committed = Queue.new, Queue.new
    reader = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        ActsAsTenant.with_tenant(@tenant) do
          ActiveRecord::Base.transaction(isolation: :repeatable_read) do
            OrgUnitActivity.count
            snapshot_taken << true
            committed.pop(timeout: 15)
            platform_name
          end
        end
      end
    end

    snapshot_taken.pop(timeout: 15) or flunk "the reader never took its snapshot"
    ActsAsTenant.with_tenant(@tenant) do
      rename_platform
      assert_equal "Platform Core", platform_name
    end
    newer = cached_version
    committed << true

    assert_equal "Platform", reader.join(15)&.value, "the older snapshot reads its own structure"
    assert_equal newer, cached_version, "and leaves the newer entry in place"
    ActsAsTenant.with_tenant(@tenant) do
      @cache.stub(:replay, ->(*) { flunk "the newer entry was dropped" }) { assert_equal "Platform Core", platform_name }
    end
  end

  should "replay past a rolled-back write's entry in a snapshot, and drop it on an ordinary load" do
    committed = ActsAsTenant.with_tenant(@tenant) { full_replay.version }
    ActsAsTenant.with_tenant(@tenant) do
      ActiveRecord::Base.transaction do
        rename_platform
        assert_equal "Platform Core", platform_name
        raise ActiveRecord::Rollback
      end
    end
    assert_equal committed + 1, cached_version, "the rolled-back write leaves its entry"

    in_snapshot = ActsAsTenant.with_tenant(@tenant) do
      ActiveRecord::Base.transaction(isolation: :repeatable_read) { platform_name }
    end
    assert_equal "Platform", in_snapshot
    assert_equal committed + 1, cached_version, "a snapshot load leaves the entry alone"

    assert_equal "Platform", ActsAsTenant.with_tenant(@tenant) { platform_name }
    assert_equal committed, cached_version, "an ordinary load drops it and keeps the committed structure"
    assert_committed_structure
  end

  private

  def rename_platform
    OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                     .rename_unit(@org[:platform], "Platform Core", effective_on: "2026-02-01")
  end

  def repository = OrgGraph::Repository.new(structure_cache: @cache)

  def platform_name = repository.load_structure.unit(@org[:platform]).name

  def in_another_thread(&block)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { ActsAsTenant.with_tenant(@tenant, &block) }
    end.value
  end

  def full_replay
    AggregateRoot::Repository.new(Rails.configuration.event_store).load(OrgGraph::StructureAggregate.new, EventStreamNaming.org_structure_stream)
  end

  def cached_version
    ActsAsTenant.with_tenant(@tenant) { @cache.version_for(EventStreamNaming.org_structure_stream) }
  end

  def assert_committed_structure
    ActsAsTenant.with_tenant(@tenant) do
      full = full_replay
      loaded = repository.load_structure

      assert_equal "Platform", loaded.unit(@org[:platform]).name
      assert_equal full.version, loaded.version
      assert_equal Marshal.dump(full), Marshal.dump(loaded)
    end
  end
end
