# frozen_string_literal: true

require "test_helper"

class Assessments::RecentActivityQueryTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @framework_id = SecureRandom.uuid_v7

    category = create(:framework_capability_category, framework_id: @framework_id)
    @cap = create(:framework_capability, category_id: category.category_id, name: "Strategic Thinking")

    @assessee = create(:person, tenant: @tenant, name: "Ada")
    @manager = create(:person, tenant: @tenant, name: "Boss", manager: nil)
    @assessee.update!(manager: @manager)
    @assignment = create(:person_framework_assignment,
      tenant: @tenant, person_id: @assessee.id, framework_id: @framework_id)

    @cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework_id, status: "open")

    # Distinct timestamps so ordering is deterministic (newest first).
    create(:assessment_level_rating,
      tenant: @tenant, cycle_id: @cycle.cycle_id, person_id: @assessee.id, framework_id: @framework_id,
      capability_stable_id: @cap.stable_id, level_ordinal: 2,
      manager_rated_frequency: "consistent", last_manager_rated_at: 4.minutes.ago,
      manager_rated_by_id: @manager.id)
    create(:evidence_item,
      tenant: @tenant, person_id: @assessee.id, framework_id: @framework_id,
      capability_stable_id: @cap.stable_id, level_ordinal: 2, recorded_at: 3.minutes.ago)
    create(:person_development_comment,
      tenant: @tenant, person_id: @assessee.id, framework_id: @framework_id,
      capability_stable_id: @cap.stable_id, level_ordinal: 2, posted_at: 2.minutes.ago)
    create(:assessment_cycle_progress, :aligning,
      tenant: @tenant, cycle: @cycle, person_id: @assessee.id)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  def items(person_ids: [ @assessee.id ], **opts)
    Assessments::RecentActivityQuery.new(person_ids: person_ids, **opts).call
  end

  context "#call" do
    should "merge activity across sources, most-recent first" do
      kinds = items.map(&:kind)
      assert_includes kinds, "manager_rated"
      assert_includes kinds, "evidence_recorded"
      assert_includes kinds, "comment_posted"
      assert_includes kinds, "alignment_started"
      # alignment_started (just now via :aligning trait) is the most recent.
      assert_equal "alignment_started", kinds.first
      occurred = items.map(&:occurred_at)
      assert_equal occurred.sort.reverse, occurred
    end

    should "resolve assessee name, assignment id, and capability name" do
      manager_item = items.find { |i| i.kind == "manager_rated" }
      assert_equal "Ada", manager_item.person_name
      assert_equal @assignment.id, manager_item.assignment_id
      assert_equal "Strategic Thinking", manager_item.capability_name
      assert_equal 2, manager_item.level_ordinal
    end

    should "mark feedback a publish stranded, and not a rating the assessment still shows on that capability" do
      @cap.update!(status: "archived")
      assert_not items.find { |i| i.kind == "evidence_recorded" }.capability_retired

      EvidenceLink.where(capability_stable_id: @cap.stable_id)
        .update_all(link_status: "removed", removed_at: Time.current, removal_reason: "framework_migration_archived")

      assert_not items.find { |i| i.kind == "manager_rated" }.capability_retired
      item = items.find { |i| i.kind == "evidence_recorded" }
      assert_equal [ "Strategic Thinking", true ], [ item.capability_name, item.capability_retired ]
    end

    should "name the retired cell, not a live origin the stranded item was later unlinked from" do
      item = EvidenceItem.last
      item.evidence_links.update_all(link_status: "removed", removed_at: 1.hour.ago)
      archived = create(:framework_capability, category_id: @cap.category_id, name: "Critical Thinking", status: "archived")
      EvidenceLink.create!(
        tenant: @tenant, evidence_item: item, person_id: @assessee.id, framework_id: @framework_id,
        capability_stable_id: archived.stable_id, level_ordinal: 3, link_status: "removed", linked_by_id: @manager.id,
        linked_at: 1.day.ago, removed_at: Time.current, removal_reason: "framework_migration_archived")

      entry = items.find { |i| i.kind == "evidence_recorded" }
      assert_equal [ archived.stable_id, 3, "Critical Thinking", true ],
        [ entry.capability_stable_id, entry.level_ordinal, entry.capability_name, entry.capability_retired ]
    end

    should "attribute the manager rating to the manager (actor differs from assessee)" do
      manager_item = items.find { |i| i.kind == "manager_rated" }
      assert_equal @manager.id, manager_item.actor_id
      assert_equal "Boss", manager_item.actor_name
      assert manager_item.actor_other?
    end

    should "respect the limit" do
      assert_equal 2, items(limit: 2).size
    end

    should "return nothing for people with no activity" do
      other = create(:person, tenant: @tenant, name: "Nobody")
      assert_empty items(person_ids: [ other.id ])
    end

    should "return nothing for an empty scope" do
      assert_empty items(person_ids: [])
    end

    should "return nothing about a forgotten person" do
      @assessee.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      assert_empty items
      assert_not Assessments::RecentActivityQuery.new(person_ids: [ @assessee.id ]).any?
    end
  end

  context "#any?" do
    should "be true when activity exists and false otherwise" do
      assert Assessments::RecentActivityQuery.new(person_ids: [ @assessee.id ]).any?
      other = create(:person, tenant: @tenant, name: "Nobody")
      assert_not Assessments::RecentActivityQuery.new(person_ids: [ other.id ]).any?
      assert_not Assessments::RecentActivityQuery.new(person_ids: []).any?
    end
  end
  context "options the MCP tool uses" do
    setup do
      @lens_role = create(:framework_role, name: "Product Manager", code: "P")
      AssessmentCycleRoleAlignment.create!(
        tenant: @tenant, cycle_id: @cycle.cycle_id, person_id: @assessee.id, framework_id: @framework_id,
        role_id: @lens_role.role_id, home: false, status: "aligning", alignment_started_at: 10.minutes.ago,
        reopened_at: 9.minutes.ago, reopened_by_id: @manager.id
      )
    end

    should "apply the window before the limit" do
      found = items(limit: 1, since: 5.minutes.ago, until_time: 3.5.minutes.ago)

      assert_equal [ "manager_rated" ], found.map(&:kind)
    end

    should "leave lens alignments and re-opens to the caller who asks" do
      refute_includes items(limit: 20).map(&:kind), "alignment_reopened"

      reopened = items(limit: 20, kinds: Assessments::RecentActivityQuery::KINDS, lens_alignments: true)
        .find { |item| item.kind == "alignment_reopened" }
      assert_equal [ "P", false ], [ reopened.role_code, reopened.home ]
    end

    should "keep one cycle's activity" do
      other = create(:assessment_cycle, :closed, tenant: @tenant, framework_id: @framework_id)

      assert_empty items(cycle_id: other.cycle_id, limit: 20)
    end
  end
end
