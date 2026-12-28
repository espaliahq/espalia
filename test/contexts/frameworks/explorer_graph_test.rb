# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class Frameworks::ExplorerGraphTest < ActiveSupport::TestCase
  include RebuildLock

  setup do
    @tenant = create(:tenant)
    @framework_id = SecureRandom.uuid_v7

    ActsAsTenant.with_tenant(@tenant) do
      Frameworks::CommandHandler.new.create_framework(@framework_id, "Engineering Growth")
    end

    aggregate = Frameworks::Aggregate.new
    aggregate.create(@framework_id, "Engineering Growth")
    @graph = Frameworks::ExplorerGraphBuilder.new(aggregate).build
  end

  def store_current
    Frameworks::ExplorerGraph.store(
      @framework_id, @graph, last_event_id: Frameworks::ExplorerGraph.stream_head(@framework_id)
    )
  end

  context ".store + .load round-trip" do
    should "persist and deserialize identically" do
      loaded = ActsAsTenant.with_tenant(@tenant) do
        store_current
        Frameworks::ExplorerGraph.load(@framework_id)
      end
      assert_equal @framework_id, loaded.framework_id
      assert_equal "Engineering Growth", loaded.name
      assert_equal [], loaded.role_families
      assert_equal [], loaded.capability_categories
    end

    should "upsert rather than create duplicate rows" do
      ActsAsTenant.with_tenant(@tenant) do
        store_current
        store_current
      end

      assert_equal 1, FrameworkExplorerGraph.where(framework_id: @framework_id).count
    end

    should "scope rows by tenant so another tenant's load misses" do
      ActsAsTenant.with_tenant(@tenant) do
        store_current
      end

      other_tenant = create(:tenant)
      loaded = ActsAsTenant.with_tenant(other_tenant) do
        Frameworks::ExplorerGraph.load(@framework_id)
      end
      assert_nil loaded, "load under a different tenant must not see the row"
    end
  end

  context ".load" do
    should "return nil when no row exists" do
      ActsAsTenant.with_tenant(@tenant) do
        assert_nil Frameworks::ExplorerGraph.load(SecureRandom.uuid_v7)
      end
    end

    should "return nil on format_version mismatch (stale row)" do
      ActsAsTenant.with_tenant(@tenant) do
        store_current
        FrameworkExplorerGraph.find_by(framework_id: @framework_id)
          .update_columns(format_version: Frameworks::ExplorerGraph::FORMAT_VERSION + 1)

        assert_nil Frameworks::ExplorerGraph.load(@framework_id)
      end
    end

    should "return nil for a row that records no stream event" do
      ActsAsTenant.with_tenant(@tenant) do
        store_current.update_columns(last_event_id: nil)

        assert_nil Frameworks::ExplorerGraph.load(@framework_id)
      end
    end

    should "return nil for a row behind its stream" do
      ActsAsTenant.with_tenant(@tenant) do
        store_current
        family_id = SecureRandom.uuid_v7
        event_store = Rails.configuration.event_store
        event_store.with_metadata(tenant_id: @tenant.id) do
          event_store.publish(
            Frameworks::Events::RoleFamilyAdded.new(
              data: { framework_id: @framework_id, role_family_id: family_id, name: "Engineering" }
            ),
            stream_name: EventStreamNaming.framework_stream(@framework_id)
          )
        end
      end

      Frameworks::Projections::PublishedState.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: Frameworks::Projections::PublishedState, tenant: @tenant)

      ActsAsTenant.with_tenant(@tenant) do
        assert_nil Frameworks::ExplorerGraph.load(@framework_id)
        assert_equal %w[Engineering],
                     Frameworks::ExplorerGraph.rebuild(@framework_id).role_families.map(&:name)
        assert Frameworks::ExplorerGraph.load(@framework_id)
      end
    end
  end

  context ".rebuild" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        handler = Frameworks::CommandHandler.new
        rfid = SecureRandom.uuid_v7
        handler.add_role_family(@framework_id, rfid, "Engineering")
      end
    end

    should "leave the row behind its stream when a write lands during the rebuild" do
      ActsAsTenant.with_tenant(@tenant) do
        build = Frameworks::ExplorerGraphBuilder.method(:new)
        landed = false
        landing = lambda do |agg|
          unless landed
            landed = true
            Frameworks::CommandHandler.new.add_role_family(@framework_id, SecureRandom.uuid_v7, "Product")
          end
          build.call(agg)
        end

        Frameworks::ExplorerGraphBuilder.stub(:new, landing) { Frameworks::ExplorerGraph.rebuild(@framework_id) }

        assert_nil Frameworks::ExplorerGraph.load(@framework_id)
      end
    end

    should "build and store the graph while a rebuild holds the framework's stream" do
      graph, loaded = ActsAsTenant.with_tenant(@tenant) do
        while_rebuilding_stream(EventStreamNaming.framework_stream(@framework_id)) do
          [ Frameworks::ExplorerGraph.rebuild(@framework_id), Frameworks::ExplorerGraph.load(@framework_id) ]
        end
      end

      assert_equal [ "Engineering" ], graph.role_families.map(&:name)
      assert_equal [ "Engineering" ], loaded.role_families.map(&:name)
    end

    should "load the aggregate, rebuild, store, and return the graph" do
      graph, loaded = ActsAsTenant.with_tenant(@tenant) do
        g = Frameworks::ExplorerGraph.rebuild(@framework_id)
        [ g, Frameworks::ExplorerGraph.load(@framework_id) ]
      end

      assert_equal 1, graph.role_families.length
      assert_equal "Engineering", graph.role_families.first.name
      assert_equal graph.framework_id, loaded.framework_id
    end
  end

  context ".rebuild_all!" do
    setup do
      @other_tenant = create(:tenant)
      @other_framework_id = SecureRandom.uuid_v7

      ActsAsTenant.with_tenant(@other_tenant) do
        Frameworks::CommandHandler.new.create_framework(@other_framework_id, "Other Framework")
      end
    end

    should "visit every framework across tenants even when called inside a tenant scope" do
      visited = []
      # Call from inside the first tenant's scope — acts_as_tenant's default
      # scope would silently filter the pluck to @tenant's frameworks only.
      # rebuild_all! must use without_tenant to see @other_tenant's too.
      ActsAsTenant.with_tenant(@tenant) do
        Frameworks::ExplorerGraph.rebuild_all! do |fid, _i, _total|
          visited << fid
        end
      end

      assert_includes visited, @framework_id
      assert_includes visited, @other_framework_id
    end
  end
end
