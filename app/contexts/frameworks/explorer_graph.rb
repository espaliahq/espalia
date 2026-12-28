# frozen_string_literal: true

# Dedicated view model for the Framework Explorer.
#
# Provides `store` / `load` / `rebuild` against the `framework_explorer_graphs`
# table, which holds one Marshal-serialized
# {Frameworks::ExplorerGraph::Framework} per framework. Written atomically
# with each framework event (see {Frameworks::Repository#with_framework});
# read by `FrameworksController` for both view and edit modes.
#
# The serialized payload's shape is tagged with {FORMAT_VERSION}, and each
# row records the last stream event it has seen. A row in an older format, or
# one behind its stream, is treated as missing on read, so the controller
# lazily rebuilds it from the aggregate.
#
module Frameworks::ExplorerGraph
  # Bump whenever the serialized graph shape changes in a
  # backwards-incompatible way. Lazy rebuild on mismatch makes the bump a
  # zero-downtime operation; running `rebuild_all!` as a deploy step
  # refreshes all rows.
  # 2: pending_archive derives from the draft's own archives, not from every
  #    archived capability (stored snapshots re-derive it on next load).
  FORMAT_VERSION = 2

  module_function

  # Serializes the graph as a plain hash tree (jsonb on the Postgres side)
  # and upserts its row. Intended to be called inside the same DB
  # transaction as the event write that produced it.
  #
  # @param framework_id [String]
  # @param graph [Frameworks::ExplorerGraph::Framework]
  # @param last_event_id [String] the stream's last event once this write lands
  # @return [FrameworkExplorerGraph]
  def store(framework_id, graph, last_event_id:)
    row = FrameworkExplorerGraph.find_or_initialize_by(framework_id: framework_id)
    row.graph_data = graph.to_hash_tree
    row.format_version = FORMAT_VERSION
    row.last_event_id = last_event_id
    row.save!
    row
  end

  # Moves a current row past events that change nothing it renders. Leaves
  # `updated_at`, and so the explorer's ETag, alone. A row that was already
  # behind stays behind, and the next load rebuilds it.
  #
  # @param framework_id [String]
  # @param from [String, nil] the stream's last event before this write
  # @param to [String] the stream's last event once this write lands
  def advance(framework_id, from:, to:)
    return if from.nil?

    FrameworkExplorerGraph.where(framework_id: framework_id, last_event_id: from)
                          .update_all(last_event_id: to)
  end

  # @param framework_id [String]
  # @return [Frameworks::ExplorerGraph::Framework, nil] nil if missing, stored
  #   under an older format version, or behind its stream
  def load(framework_id)
    row = FrameworkExplorerGraph.find_by(framework_id: framework_id)
    return nil if row.nil?
    return nil if row.format_version != FORMAT_VERSION
    return nil if row.last_event_id.nil?
    return nil if row.last_event_id != stream_head(framework_id, tenant: ActsAsTenant.current_tenant || row.tenant)

    Frameworks::ExplorerGraph::Framework.from_hash_tree(row.graph_data)
  end

  # @param framework_id [String]
  # @param tenant [Tenant] the framework's tenant
  # @return [String, nil] the id of the framework stream's last event
  def stream_head(framework_id, tenant: ActsAsTenant.current_tenant)
    Rails.configuration.event_store
         .read.stream(EventStreamNaming.framework_stream(framework_id, tenant: tenant)).last&.event_id
  end

  # Loads the aggregate, builds a fresh graph, stores it. Used as a lazy
  # fallback when `load` returns nil, and by {rebuild_all!} after a
  # FORMAT_VERSION bump. Takes no write guard, so a page still loads while a
  # rebuild holds the framework's stream.
  #
  # Falls back to the AR-based builder when the event stream is empty (test
  # factories that create `FrameworkState::Framework` rows directly bypass
  # the command path and therefore have no events). Snapshots are not
  # persisted in that case — there's no authoritative aggregate to keep
  # them in sync with.
  #
  # @param framework_id [String]
  # @return [Frameworks::ExplorerGraph::Framework]
  def rebuild(framework_id)
    # Read before the aggregate loads: a write landing in between then leaves
    # the row behind its stream, so the next load rebuilds instead of trusting it.
    head = stream_head(framework_id)
    aggregate = Frameworks::Repository.new.read_framework(framework_id)

    if aggregate.framework_id
      graph = Frameworks::ExplorerGraphBuilder.new(aggregate).build
      store(framework_id, graph, last_event_id: head)
      return graph
    end

    ar_framework = FrameworkState::Framework.find_by(framework_id: framework_id)
    raise "No framework #{framework_id} in event stream or AR read model" unless ar_framework

    Frameworks::ExplorerGraph::ArBuilder.new(ar_framework).build
  end

  # Rebuilds every framework's graph across every tenant. Run after a
  # FORMAT_VERSION bump.
  #
  # The initial enumeration uses `ActsAsTenant.without_tenant` so a caller
  # holding an ambient tenant context (mid-request, or a seed/rake step
  # that ran `with_tenant` earlier) still sees every framework. The
  # per-framework rebuild then re-enters the correct tenant for its events.
  #
  # @yield [framework_id, index, total]
  def rebuild_all!
    ids = ActsAsTenant.without_tenant do
      FrameworkState::Framework.pluck(:framework_id, :tenant_id)
    end
    ids.each_with_index do |(fid, tenant_id), i|
      ActsAsTenant.with_tenant(Tenant.find(tenant_id)) do
        rebuild(fid)
      end
      yield(fid, i + 1, ids.size) if block_given?
    end
  end
end
