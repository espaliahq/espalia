# frozen_string_literal: true

require "test_helper"

class Assessments::ActivityFeedQueryTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @framework_id = SecureRandom.uuid_v7
    @role_id = SecureRandom.uuid_v7
    @level_id = SecureRandom.uuid_v7
    @cap_sid = SecureRandom.uuid_v7

    ActsAsTenant.with_tenant(@tenant) do
      @assessee = create(:person, tenant: @tenant, name: "Assessee")
      @manager = create(:person, tenant: @tenant, name: "Dana Lee")
      @peer = create(:person, tenant: @tenant, name: "Peer")
      @assessee.update!(manager: @manager)

      @assignment = create(:person_framework_assignment,
        tenant: @tenant, person_id: @assessee.id, framework_id: @framework_id,
        role_id: @role_id, level_id: @level_id)

      handler = PersonDevelopment::CommandHandler.new
      cycle_handler = AssessmentCycles::CommandHandler.new
      handler.assign_to_framework(@assessee.id, @framework_id, @role_id, @level_id)
      @cycle_id = SecureRandom.uuid_v7
      cycle_handler.define_cycle(@cycle_id, @framework_id, "Q1", "regular", 1,
        defined_by: @assessee.id)
      cycle_handler.enroll(@cycle_id, @assessee.id, enrolled_by: @assessee.id)

      handler.rate_self(@assessee.id, @framework_id, @cap_sid,
        level_ordinal: 2, frequency: "consistent", cycle_id: @cycle_id, comment: "Self note")
      handler.rate_as_manager(@assessee.id, @framework_id, @cap_sid,
        level_ordinal: 2, frequency: "occasional", cycle_id: @cycle_id, comment: "Mgr note",
        rated_by_id: @manager.id)

      @evidence_id = SecureRandom.uuid_v7
      handler.record_evidence(@assessee.id, @framework_id, @evidence_id,
        capability_stable_id: @cap_sid, level_ordinal: 2, source: "self",
        evidence_type: "project_outcome", content: "Shipped X.", author_id: @assessee.id,
        title: "Launch", valence: "demonstrated")
    end
  end

  context "as the assessee (viewer_sees_all, alignment not started)" do
    setup do
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: false)
    end

    should "include the self-rating event" do
      assert_includes @entries.map(&:kind), "self_rated"
    end

    should "include the evidence event" do
      assert_includes @entries.map(&:kind), "evidence_recorded"
    end

    should "hide the manager-rating event until alignment starts" do
      refute_includes @entries.map(&:kind), "manager_rated"
    end

    should "be reverse-chronological" do
      timestamps = @entries.map(&:occurred_at).compact
      assert_equal timestamps.sort.reverse, timestamps
    end
  end

  context "as the assessee, alignment in progress" do
    setup do
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: true)
    end

    should "now include the manager-rating event" do
      assert_includes @entries.map(&:kind), "manager_rated"
    end
  end

  context "as the manager (sees_all, manager context)" do
    setup do
      @entries = run_query(viewer: @manager, sees_all: true, context: :manager,
        alignment_started: false)
    end

    should "include both rating perspectives" do
      kinds = @entries.map(&:kind)
      assert_includes kinds, "self_rated"
      assert_includes kinds, "manager_rated"
      assert_includes kinds, "evidence_recorded"
    end

    should "resolve the rating manager's name into the entry payload" do
      entry = @entries.find { |e| e.kind == "manager_rated" }
      assert_equal "Dana Lee", entry.payload[:actor_name],
        "expected the query to resolve rated_by_id to the rater's name"
    end
  end

  context "alignment actor attribution" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        handler = PersonDevelopment::CommandHandler.new
        handler.start_alignment(@assessee.id, @framework_id, @cycle_id, started_by_id: @manager.id,
          cell_keys: [ [ @cap_sid, 2 ] ])
        handler.align_assessment(@assessee.id, @framework_id, @cap_sid,
          level_ordinal: 2, aligned_frequency: "consistent", cycle_id: @cycle_id,
          aligned_by_id: @manager.id)
      end
      @entries = run_query(viewer: @manager, sees_all: true, context: :alignment,
        alignment_started: true)
    end

    should "resolve the aligner's name into the entry payload" do
      entry = @entries.find { |e| e.kind == "assessment_aligned" }
      assert_equal "Dana Lee", entry.payload[:actor_name]
    end
  end

  context "alignment re-opened" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        handler = PersonDevelopment::CommandHandler.new
        handler.start_alignment(@assessee.id, @framework_id, @cycle_id, started_by_id: @manager.id)
        handler.complete_alignment(@assessee.id, @framework_id, @cycle_id, completed_by_id: @manager.id)
        handler.reopen_alignment(@assessee.id, @framework_id, @cycle_id, reopened_by_id: @manager.id)
      end
      @entries = run_query(viewer: @manager, sees_all: true, context: :alignment,
        alignment_started: true)
    end

    should "emit an alignment_reopened entry anchored to the cycle, in the alignment group" do
      entry = @entries.find { |e| e.kind == "alignment_reopened" }
      assert_not_nil entry
      assert_equal @cycle_id, entry.cycle_id
      assert_equal @manager.id, entry.payload[:reopened_by_id]
      assert_equal "alignment", Views::Assessments::Activity::Entry::KIND_GROUP[entry.kind]
    end

    should "be visible to the assessee too (alignment milestone, not private)" do
      entries = run_query(viewer: @assessee, sees_all: true, context: :alignment,
        alignment_started: true)
      assert entries.any? { |e| e.kind == "alignment_reopened" }
    end
  end

  context "declared explorations" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        family = create(:framework_role_family, framework_id: @framework_id)
        @pm = create(:framework_role, role_family_id: family.role_family_id, name: "Product Manager", code: "PM")
        handler = PersonDevelopment::CommandHandler.new
        @exploration_id = SecureRandom.uuid_v7
        handler.start_exploration(@assessee.id, @framework_id, @exploration_id, target_role_id: @pm.role_id,
          target_level_id: SecureRandom.uuid_v7, target_level_ordinal: 3, started_by_id: @assessee.id,
          note: "Curious about discovery")
        handler.close_exploration(@assessee.id, @framework_id, @exploration_id, closed_by_id: @manager.id,
          outcome: "not_now", note: "After the launch")
      end
    end

    should "emit framework-level started and closed entries in the alignment group, naming the role" do
      entries = run_query(viewer: @manager, sees_all: true, context: :manager, alignment_started: false)
      started = entries.find { |e| e.kind == "exploration_started" }
      closed = entries.find { |e| e.kind == "exploration_closed" }

      assert_equal "Assessee", started.payload[:actor_name]
      assert_equal "Product Manager · PM3", started.payload[:role_label]
      assert_equal "Curious about discovery", started.payload[:note]
      assert started.payload[:by_assessee]
      assert_equal({ as_role: @pm.role_id, as_level: 3 }, started.payload[:lens].symbolize_keys)
      assert_nil started.capability_stable_id
      assert_equal "Dana Lee", closed.payload[:actor_name]
      assert_equal "Product Manager · PM3", closed.payload[:role_label], "the close names the start's role"
      assert_equal "not_now", closed.payload[:outcome]
      %w[exploration_started exploration_closed].each do |kind|
        assert_equal "alignment", Views::Assessments::Activity::Entry::KIND_GROUP[kind]
      end
    end

    should "be visible to the assessee before any alignment" do
      kinds = run_query(viewer: @assessee, sees_all: true, context: :self, alignment_started: false).map(&:kind)
      assert_includes kinds, "exploration_started"
      assert_includes kinds, "exploration_closed"
    end

    should "be hidden from a viewer who doesn't see the whole assessment" do
      kinds = run_query(viewer: @peer, sees_all: false, context: :manager, alignment_started: false).map(&:kind)
      refute_includes kinds, "exploration_started"
    end
  end

  context "as a peer (sees_all = false)" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @peer_evidence_id = SecureRandom.uuid_v7
        PersonDevelopment::CommandHandler.new.record_evidence(
          @assessee.id, @framework_id, @peer_evidence_id,
          capability_stable_id: @cap_sid, level_ordinal: 1, source: "peer",
          evidence_type: "peer_feedback", content: "Strong collaborator",
          author_id: @peer.id, valence: "demonstrated"
        )
      end
      @entries = run_query(viewer: @peer, sees_all: false, context: :manager,
        alignment_started: false)
    end

    should "hide manager rating events entirely" do
      refute_includes @entries.map(&:kind), "manager_rated"
    end

    should "show only the peer's own evidence" do
      evidence_entries = @entries.select { |e| e.kind == "evidence_recorded" }
      assert_equal 1, evidence_entries.size
      assert_equal "peer_feedback", evidence_entries.first.payload.evidence_type
    end
  end

  context "unplaced evidence" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @unplaced_id = SecureRandom.uuid_v7
        PersonDevelopment::CommandHandler.new.record_evidence(
          @assessee.id, @framework_id, @unplaced_id,
          source: "peer", evidence_type: "peer_feedback", content: "Great incident call",
          author_id: @peer.id
        )
      end
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: false)
    end

    should "surface the item as a framework-scoped evidence entry with no cell" do
      entry = @entries.find { |e| e.id == "evidence_recorded:#{@unplaced_id}" }
      assert_not_nil entry
      assert_equal "evidence_recorded", entry.kind
      assert_nil entry.capability_stable_id
      assert_nil entry.level_ordinal
      assert_nil entry.capability_name
    end
  end

  context "feedback a publish stranded" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        EvidenceLink.where(evidence_id: @evidence_id)
          .update_all(link_status: "removed", removed_at: Time.current, removal_reason: "framework_migration_archived")
      end
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self, alignment_started: false)
    end

    should "read as waiting to be placed, on no cell" do
      entry = @entries.find { |e| e.id == "evidence_recorded:#{@evidence_id}" }
      assert_equal [ nil, nil, nil ], [ entry.capability_stable_id, entry.level_ordinal, entry.capability_name ]
    end
  end

  # `EvidenceRelinked` is no longer emitted (the user-facing "move" action
  # was dropped in favour of add-link + remove-link), but historical streams
  # still contain it and the activity feed must keep rendering those entries.
  # Inject the event directly to exercise that path.
  context "relinked evidence (historical event)" do
    setup do
      @new_cap_stable = SecureRandom.uuid_v7
      event = PersonDevelopment::Events::EvidenceRelinked.new(
        data: {
          evidence_id: @evidence_id,
          previous_capability_stable_id: @cap_sid, previous_level_ordinal: 2,
          new_capability_stable_id: @new_cap_stable, new_level_ordinal: 4,
          relinked_by_id: @assessee.id, rationale: "Better fit at L4"
        },
        metadata: { tenant_id: @tenant.id, person_id: @assessee.id, framework_id: @framework_id }
      )
      ActsAsTenant.with_tenant(@tenant) do
        stream = EventStreamNaming.person_development_stream(@assessee.id, @framework_id)
        Rails.configuration.event_store.append(event, stream_name: stream)
        # Apply to the projection so the EvidenceItem origin columns move,
        # matching how the live subscriber would have handled it historically.
        PersonDevelopment::Projections::EvidenceCollection.new.call(event)
      end
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: true)
    end

    should "include an evidence_relinked entry on top of the original recorded entry" do
      kinds = @entries.map(&:kind)
      assert_includes kinds, "evidence_recorded"
      assert_includes kinds, "evidence_relinked"
    end

    should "anchor the relink entry to the new (capability, level) coord" do
      relink = @entries.find { |e| e.kind == "evidence_relinked" }
      assert_equal @new_cap_stable, relink.capability_stable_id
      assert_equal 4, relink.level_ordinal
    end

    should "attribute the relink to the actor who moved it" do
      relink = @entries.find { |e| e.kind == "evidence_relinked" }
      assert_equal "Assessee", relink.payload[:actor_name]
    end

    should "carry the previous coords + rationale on the payload" do
      relink = @entries.find { |e| e.kind == "evidence_relinked" }
      assert_equal @cap_sid, relink.payload[:previous_capability_stable_id]
      assert_equal 2, relink.payload[:previous_level_ordinal]
      assert_equal "Better fit at L4", relink.payload[:rationale]
    end
  end

  context "evidence link add/remove" do
    setup do
      @other_cap = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        handler = PersonDevelopment::CommandHandler.new
        handler.add_evidence_link(@assessee.id, @framework_id, @evidence_id,
          capability_stable_id: @other_cap, level_ordinal: 3,
          linked_by_id: @assessee.id, rationale: "Also applies here", valence: "demonstrated")
        handler.remove_evidence_link(@assessee.id, @framework_id, @evidence_id,
          capability_stable_id: @cap_sid, level_ordinal: 2,
          removed_by_id: @assessee.id, reason: "Mislinked")
      end
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: false)
    end

    should "emit an evidence_linked entry anchored to the new cell, grouped under evidence" do
      linked = @entries.find { |e| e.kind == "evidence_linked" }
      assert_not_nil linked
      assert_equal @other_cap, linked.capability_stable_id
      assert_equal 3, linked.level_ordinal
      assert_equal "Also applies here", linked.payload[:rationale]
      assert_equal "Launch", linked.payload[:evidence_title]
      assert_equal "Assessee", linked.payload[:actor_name]
      assert_equal "evidence", Views::Assessments::Activity::Entry::KIND_GROUP[linked.kind]
    end

    should "emit an evidence_unlinked entry anchored to the removed cell" do
      unlinked = @entries.find { |e| e.kind == "evidence_unlinked" }
      assert_not_nil unlinked
      assert_equal @cap_sid, unlinked.capability_stable_id
      assert_equal 2, unlinked.level_ordinal
      assert_equal "Mislinked", unlinked.payload[:reason]
      assert_equal "Assessee", unlinked.payload[:actor_name]
    end

    should "carry the link's valence on the evidence_linked payload" do
      linked = @entries.find { |e| e.kind == "evidence_linked" }
      assert_equal "demonstrated", linked.payload[:valence]
    end

    should "hide link changes a peer did not perform" do
      entries = run_query(viewer: @peer, sees_all: false, context: :self,
        alignment_started: false)
      kinds = entries.map(&:kind)
      refute_includes kinds, "evidence_linked"
      refute_includes kinds, "evidence_unlinked"
    end
  end

  context "evidence link revalence" do
    setup do
      @other_cap = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        handler = PersonDevelopment::CommandHandler.new
        handler.add_evidence_link(@assessee.id, @framework_id, @evidence_id,
          capability_stable_id: @other_cap, level_ordinal: 3,
          linked_by_id: @assessee.id, valence: "demonstrated")
        handler.set_evidence_link_valence(@assessee.id, @framework_id, @evidence_id,
          capability_stable_id: @other_cap, level_ordinal: 3,
          valence: "growth_area", changed_by_id: @assessee.id)
      end
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: false)
    end

    should "emit an evidence_revalenced entry anchored to the cell, grouped under evidence" do
      entry = @entries.find { |e| e.kind == "evidence_revalenced" }
      assert_not_nil entry
      assert_equal @other_cap, entry.capability_stable_id
      assert_equal 3, entry.level_ordinal
      assert_equal "growth_area", entry.payload[:valence]
      assert_equal "demonstrated", entry.payload[:previous_valence]
      assert_equal "Launch", entry.payload[:evidence_title]
      assert_equal "Assessee", entry.payload[:actor_name]
      assert_equal "evidence", Views::Assessments::Activity::Entry::KIND_GROUP[entry.kind]
    end

    should "show a suggestion accepted with the link's valence as an accept, not a reclassification" do
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.set_evidence_link_valence(@assessee.id, @framework_id, @evidence_id,
          capability_stable_id: @other_cap, level_ordinal: 3, valence: "growth_area",
          changed_by_id: @assessee.id, via_suggestion_id: SecureRandom.uuid_v7)
      end
      kinds = run_query(viewer: @assessee, sees_all: true, context: :self, alignment_started: false).map(&:kind)

      assert_equal 1, kinds.count("evidence_revalenced")
      assert_equal 1, kinds.count("evidence_suggestion_accepted")
      assert_equal "evidence", Views::Assessments::Activity::Entry::KIND_GROUP["evidence_suggestion_accepted"]
    end

    should "hide a revalence a peer did not perform" do
      entries = run_query(viewer: @peer, sees_all: false, context: :self,
        alignment_started: false)
      refute_includes entries.map(&:kind), "evidence_revalenced"
    end
  end

  context "suggestion dismissal" do
    setup do
      @suggested_cap = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::Repository.new.with_person_development(@assessee.id, @framework_id) do |aggregate|
          aggregate.suggest_placements(@evidence_id, proposals: [
            { capability_stable_id: @suggested_cap, level_ordinal: 3, valence: "demonstrated", confidence: "0.8", rationale: nil }
          ], provider: "anthropic", model: "test-model", prompt_version: "v1", generated_at: "2026-11-24T10:00:00Z")
        end
        suggestion_id = EvidencePlacementSuggestion.pending.for_evidence(@evidence_id).sole.id
        PersonDevelopment::Repository.new.with_person_development(@assessee.id, @framework_id) do |aggregate|
          aggregate.dismiss_suggestion(suggestion_id, evidence_id: @evidence_id, dismissed_by_id: @manager.id, reason: "Not this one")
        end
      end
    end

    should "emit an entry on the suggestion's cell, grouped under evidence, with the reason" do
      entry = run_query(viewer: @assessee, sees_all: true, context: :self, alignment_started: false)
        .find { |e| e.kind == Assessments::ActivityFeedQuery::SUGGESTION_DISMISSED_KIND }

      assert_equal [ @suggested_cap, 3 ], [ entry.capability_stable_id, entry.level_ordinal ]
      assert_equal "Not this one", entry.payload[:reason]
      assert_equal "Dana Lee", entry.payload[:actor_name]
      assert_equal "Launch", entry.payload[:evidence_title]
      assert_equal "evidence", Views::Assessments::Activity::Entry::KIND_GROUP[entry.kind]
    end

    should "show it to whoever dismissed it, and to no other viewer who doesn't see the whole assessment" do
      kind = Assessments::ActivityFeedQuery::SUGGESTION_DISMISSED_KIND

      assert_includes run_query(viewer: @manager, sees_all: false, context: :manager, alignment_started: false).map(&:kind), kind
      refute_includes run_query(viewer: @peer, sees_all: false, context: :self, alignment_started: false).map(&:kind), kind
    end
  end

  context "framework version migration" do
    setup do
      # Inject a FrameworkVersionMigrated event on the assessee's PD stream
      # — two mappings, one survivor + one archived.
      survivor_stable_id = SecureRandom.uuid_v7
      orphan_stable_id = SecureRandom.uuid_v7

      ActsAsTenant.with_tenant(@tenant) do
        # The activity feed query looks up capability names via the
        # FrameworkState read model — seed both stable_ids so the entries
        # render with names.
        cat = create(:framework_capability_category, framework_id: @framework_id, name: "Eng")
        create(:framework_capability, category_id: cat.category_id,
          stable_id: survivor_stable_id, name: "Survivor")
        create(:framework_capability, category_id: cat.category_id,
          stable_id: orphan_stable_id, name: "Old Cap", status: "archived")
      end

      event = PersonDevelopment::Events::FrameworkVersionMigrated.new(
        data: {
          framework_id: @framework_id, old_version: 1, new_version: 2,
          mappings: [
            { from_stable_id: SecureRandom.uuid_v7, to_stable_id: survivor_stable_id,
              mapping_type: "same", requires_reassessment: false,
              from_capability_name: "Old Survivor Sibling", to_capability_name: "Survivor",
              counts: { ratings: 1, evidence: 0, comments: 0 } },
            { from_stable_id: orphan_stable_id, to_stable_id: nil,
              mapping_type: "archived", requires_reassessment: false,
              from_capability_name: "Old Cap", to_capability_name: nil,
              counts: { ratings: 1, evidence: 0, comments: 0 } }
          ]
        },
        metadata: { tenant_id: @tenant.id, person_id: @assessee.id, framework_id: @framework_id }
      )
      ActsAsTenant.with_tenant(@tenant) do
        stream = EventStreamNaming.person_development_stream(@assessee.id, @framework_id)
        Rails.configuration.event_store.append(event, stream_name: stream)
      end

      @survivor_stable_id = survivor_stable_id
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: false)
    end

    should "emit a capability_migrated entry anchored to the survivor stable_id" do
      cap_migrated = @entries.find { |e| e.kind == "capability_migrated" }
      assert_not_nil cap_migrated
      assert_equal @survivor_stable_id, cap_migrated.capability_stable_id
      assert_equal "Survivor", cap_migrated.capability_name
      assert_equal "same", cap_migrated.payload[:mapping_type]
    end

    should "emit a capabilities_orphaned envelope listing archived/split mappings" do
      orphan = @entries.find { |e| e.kind == "capabilities_orphaned" }
      assert_not_nil orphan
      assert_equal 1, orphan.payload[:orphaned].size
      assert_equal "archived", orphan.payload[:orphaned].first[:mapping_type]
    end
  end

  context "withdrawn evidence" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.withdraw_evidence(
          @assessee.id, @framework_id, @evidence_id,
          withdrawn_by_id: @assessee.id, reason: "Wrong fit"
        )
      end
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: true)
    end

    should "include both recorded and withdrawn entries" do
      kinds = @entries.map(&:kind)
      assert_includes kinds, "evidence_recorded"
      assert_includes kinds, "evidence_withdrawn"
    end
  end

  private

  context "evidence-linkage discussion comments" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        PersonDevelopment::CommandHandler.new.post_comment(
          @assessee.id, @framework_id, SecureRandom.uuid_v7,
          commentable_type: PersonDevelopmentComment::EVIDENCE_LINK,
          capability_stable_id: @cap_sid, level_ordinal: 2,
          evidence_id: @evidence_id,
          body: "Is this a growth signal?", author_id: @manager.id
        )
      end
      @entries = run_query(viewer: @assessee, sees_all: true, context: :self,
        alignment_started: false)
      @entry = @entries.find { |e| e.kind == "evidence_link_commented" }
    end

    should "emit an evidence_link_commented entry anchored to the cell" do
      assert_not_nil @entry
      assert_equal @cap_sid, @entry.capability_stable_id
      assert_equal 2, @entry.level_ordinal
    end

    should "hydrate the discussed evidence author's name onto the payload" do
      assert_equal "Assessee", @entry.payload.evidence_author_name
    end

    should "land under the comments filter chip" do
      assert_equal "comments",
        Views::Assessments::Activity::Entry::KIND_GROUP["evidence_link_commented"]
    end
  end

  context "calibration rating-revisit requests" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @session_id = SecureRandom.uuid_v7
        PersonDevelopment::CommandHandler.new.request_rating_revisit(
          @assessee.id, @framework_id,
          capability_stable_id: @cap_sid, level_ordinal: 2,
          calibration_session_id: @session_id, rater_id: @manager.id,
          note: "The room compared against two peers", session_name: "Engineering calibration",
          requested_by_id: @manager.id
        )
      end
    end

    should "emit a cell-anchored entry with names and the note for the manager" do
      entries = run_query(viewer: @manager, sees_all: true, context: :manager, alignment_started: false)
      entry = entries.find { |e| e.kind == "rating_revisit_requested" }

      assert_not_nil entry
      assert_equal @cap_sid, entry.capability_stable_id
      assert_equal 2, entry.level_ordinal
      assert_equal "Dana Lee", entry.payload[:rater_name]
      assert_equal "The room compared against two peers", entry.payload[:note]
      assert_equal "Engineering calibration", entry.payload[:session_name]
    end

    should "hide it from the assessee before alignment (manager-rating privacy gate)" do
      entries = run_query(viewer: @assessee, sees_all: true, context: :self, alignment_started: false)
      assert_nil entries.find { |e| e.kind == "rating_revisit_requested" }
    end

    should "show it to the assessee once alignment has started" do
      entries = run_query(viewer: @assessee, sees_all: true, context: :self, alignment_started: true)
      assert_not_nil entries.find { |e| e.kind == "rating_revisit_requested" }
    end

    should "hide it from peers" do
      entries = run_query(viewer: @peer, sees_all: false, context: :self, alignment_started: true)
      assert_nil entries.find { |e| e.kind == "rating_revisit_requested" }
    end

    should "land under the ratings filter chip" do
      assert_equal "ratings",
        Views::Assessments::Activity::Entry::KIND_GROUP["rating_revisit_requested"]
    end
  end

  def run_query(viewer:, sees_all:, context:, alignment_started:)
    ActsAsTenant.with_tenant(@tenant) do
      Assessments::ActivityFeedQuery.new(
        assignment: @assignment.reload,
        context: context,
        viewer_person_id: viewer.id,
        viewer_sees_all: sees_all,
        alignment_started: alignment_started
      ).call
    end
  end
end
