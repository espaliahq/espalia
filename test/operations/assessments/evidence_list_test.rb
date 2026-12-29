# frozen_string_literal: true

require "test_helper"

# Covers the assessment → capability → evidence read drill-in: scoping by
# capability and level, multi-link exposure, active-only filtering,
# identifier resolution (capability_id or stable_id), and the policy gate.
class Operations::Assessments::EvidenceListTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant, email: @user.email, name: "Alice")
      @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: @person, role: :member)

      @framework_id = SecureRandom.uuid_v7
      create(:framework_state, framework_id: @framework_id, name: "Eng")
      rf = create(:framework_role_family, framework_id: @framework_id, name: "Eng")
      @role  = create(:framework_role, role_family_id: rf.role_family_id, name: "SWE", code: "E", track: "ic")
      create(:framework_level, role_id: @role.role_id, ordinal: 2, title: "Mid", code: "E2")
      create(:framework_level, role_id: @role.role_id, ordinal: 3, title: "Senior", code: "E3")
      cat = create(:framework_capability_category, framework_id: @framework_id, name: "Thinking", ordinal: 1)
      @cap = create(:framework_capability, category_id: cat.category_id, name: "Critical Thinking")
      @other_cap = create(:framework_capability, category_id: cat.category_id, name: "Communication")
      create(:framework_capability_role_binding,
        capability_id: @cap.capability_id, role_id: @role.role_id, weight: 1.0)
      create(:framework_capability_role_binding,
        capability_id: @other_cap.capability_id, role_id: @role.role_id, weight: 1.0)
      create(:framework_behavioural_expectation,
        capability_id: @cap.capability_id, level_ordinal: 2, description: "Asks clarifying questions")

      @pd = PersonDevelopment::CommandHandler.new
      @pd.assign_to_framework(@person.id, @framework_id, @role.role_id,
        FrameworkState::Level.find_by(role_id: @role.role_id, ordinal: 2).level_id)
      @assignment = PersonFrameworkAssignment.for_person(@person.id).first

      # One item on (cap, L2), also linked to (other_cap, L3).
      @evidence_id = SecureRandom.uuid_v7
      @pd.record_evidence(@person.id, @framework_id, @evidence_id,
        capability_stable_id: @cap.stable_id, level_ordinal: 2,
        source: "self", evidence_type: "project_outcome",
        title: "Shipped X", content: "Led the migration", author_id: @person.id, valence: "demonstrated")
      @pd.add_evidence_link(@person.id, @framework_id, @evidence_id,
        capability_stable_id: @other_cap.stable_id, level_ordinal: 3, linked_by_id: @person.id, valence: "demonstrated")
    end
    @context = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @person)
  end

  def call_op(params)
    ActsAsTenant.with_tenant(@tenant) do
      Operations::Assessments::EvidenceList.call(context: @context, params: params)
    end
  end

  context "scoping" do
    should "list evidence linked to the capability across levels when no level given" do
      result = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.stable_id)
      assert_equal 1, result[:evidence].size
      assert_equal @evidence_id, result[:evidence].first[:evidence_id]
      assert_nil result[:level_ordinal]
    end

    should "narrow to a single cell when level_ordinal is given" do
      hit = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.stable_id, level_ordinal: 2)
      assert_equal 1, hit[:evidence].size

      miss = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.stable_id, level_ordinal: 3)
      assert_empty miss[:evidence]
    end

    should "surface a multi-linked item under its other capability too" do
      result = call_op(assignment_id: @assignment.id, capability_stable_id: @other_cap.stable_id)
      assert_equal [ @evidence_id ], result[:evidence].map { |e| e[:evidence_id] }
    end
  end

  context "unplaced items" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @unplaced_id = SecureRandom.uuid_v7
        @pd.record_evidence(@person.id, @framework_id, @unplaced_id,
          source: "self", evidence_type: "observation", content: "Not sure where this goes", author_id: @person.id)
      end
    end

    should "list them when no capability is given, and keep them out of a capability's list" do
      result = call_op(assignment_id: @assignment.id)
      assert_equal true, result[:unplaced]
      assert_nil result[:capability_stable_id]
      assert_equal [ @unplaced_id ], result[:evidence].map { |e| e[:evidence_id] }
      assert_empty result[:evidence].first[:links]

      placed = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.stable_id)
      assert_equal false, placed[:unplaced]
      refute_includes placed[:evidence].map { |e| e[:evidence_id] }, @unplaced_id
    end

    should "name the retired capability an unplaced item was stranded on, and nothing for one never placed" do
      ActsAsTenant.with_tenant(@tenant) do
        @pd.remove_evidence_link(@person.id, @framework_id, @evidence_id, capability_stable_id: @other_cap.stable_id,
          level_ordinal: 3, removed_by_id: @person.id)
        @pd.migrate_framework_version(@person.id, @framework_id, 1, 2,
          [ { from_stable_id: @cap.stable_id, to_stable_id: nil, mapping_type: "archived", requires_reassessment: false } ])
        @cap.update!(status: "archived")
      end

      retired = call_op(assignment_id: @assignment.id)[:evidence].to_h { |e| [ e[:evidence_id], e[:retired_capability] ] }
      assert_equal({ capability_stable_id: @cap.stable_id, name: "Critical Thinking" }, retired[@evidence_id])
      assert_nil retired[@unplaced_id]
    end

    should "name the capability whose retirement stranded the item, not its first cell" do
      ActsAsTenant.with_tenant(@tenant) do
        @pd.remove_evidence_link(@person.id, @framework_id, @evidence_id, capability_stable_id: @cap.stable_id,
          level_ordinal: 2, removed_by_id: @person.id)
        @pd.migrate_framework_version(@person.id, @framework_id, 1, 2,
          [ { from_stable_id: @other_cap.stable_id, to_stable_id: nil, mapping_type: "archived", requires_reassessment: false } ])
        @other_cap.update!(status: "archived")
      end

      retired = call_op(assignment_id: @assignment.id)[:evidence].to_h { |e| [ e[:evidence_id], e[:retired_capability] ] }
      assert_equal({ capability_stable_id: @other_cap.stable_id, name: "Communication" }, retired[@evidence_id])
    end

    should "drop an item from the unplaced list once it is placed" do
      ActsAsTenant.with_tenant(@tenant) do
        @pd.add_evidence_link(@person.id, @framework_id, @unplaced_id,
          capability_stable_id: @cap.stable_id, level_ordinal: 2, linked_by_id: @person.id, valence: "demonstrated")
      end
      assert_empty call_op(assignment_id: @assignment.id)[:evidence]
    end

    should "refuse a blank capability as a mistake rather than listing unplaced items" do
      err = assert_raises(Operations::Base::ParameterError) do
        call_op(assignment_id: @assignment.id, capability_stable_id: "", level_ordinal: 2)
      end
      assert_match(/capability_stable_id/, err.message)
    end

    should "refuse a level without a capability" do
      err = assert_raises(Operations::Base::ParameterError) do
        call_op(assignment_id: @assignment.id, level_ordinal: 2)
      end
      assert_match(/capability_stable_id/, err.message)
    end
  end

  context "item payload" do
    should "carry content, author, and the full set of active links" do
      item = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.stable_id)[:evidence].first
      assert_equal "project_outcome", item[:evidence_type]
      assert_equal "Shipped X", item[:title]
      assert_equal "Led the migration", item[:content]
      assert_equal "self", item[:source]
      assert_equal @person.id, item.dig(:author, :id)
      assert_equal "Alice", item.dig(:author, :name)
      assert_includes item[:links], { capability_stable_id: @cap.stable_id, level_ordinal: 2, valence: "demonstrated" }
      assert_includes item[:links], { capability_stable_id: @other_cap.stable_id, level_ordinal: 3, valence: "demonstrated" }
    end
  end

  context "active-only" do
    should "omit withdrawn items" do
      ActsAsTenant.with_tenant(@tenant) do
        @pd.withdraw_evidence(@person.id, @framework_id, @evidence_id, withdrawn_by_id: @person.id)
      end
      result = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.stable_id)
      assert_empty result[:evidence]
    end

    should "omit a removed link but keep the item under its remaining cell" do
      ActsAsTenant.with_tenant(@tenant) do
        @pd.remove_evidence_link(@person.id, @framework_id, @evidence_id,
          capability_stable_id: @other_cap.stable_id, level_ordinal: 3, removed_by_id: @person.id)
      end
      gone = call_op(assignment_id: @assignment.id, capability_stable_id: @other_cap.stable_id)
      assert_empty gone[:evidence]

      kept = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.stable_id)
      item = kept[:evidence].first
      assert_equal [ { capability_stable_id: @cap.stable_id, level_ordinal: 2, valence: "demonstrated" } ], item[:links]
    end
  end

  context "identifier resolution" do
    should "accept a version-specific capability_id in the capability_stable_id argument" do
      result = call_op(assignment_id: @assignment.id, capability_stable_id: @cap.capability_id)
      assert_equal [ @evidence_id ], result[:evidence].map { |e| e[:evidence_id] }
      assert_equal @cap.stable_id, result[:capability_stable_id]
    end

    should "raise when the identifier matches no capability in the framework" do
      assert_raises(ActiveRecord::RecordNotFound) do
        call_op(assignment_id: @assignment.id, capability_stable_id: SecureRandom.uuid_v7)
      end
    end
  end

  context "policy" do
    should "deny a peer who neither owns nor manages the assessment" do
      other_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        other_person = create(:person, tenant: @tenant, email: other_user.email)
        tu = create(:tenant_user, tenant: @tenant, user: other_user, person: other_person, role: :member)
        ctx = AuthorizationContext.new(user: other_user, tenant_user: tu, person: other_person)
        assert_raises(Pundit::NotAuthorizedError) do
          Operations::Assessments::EvidenceList.call(
            context: ctx,
            params: { assignment_id: @assignment.id, capability_stable_id: @cap.stable_id }
          )
        end
      end
    end

    should "permit the assessee's manager to see all evidence" do
      mgr_user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        manager = create(:person, tenant: @tenant, email: mgr_user.email, name: "Boss")
        tu = create(:tenant_user, tenant: @tenant, user: mgr_user, person: manager, role: :member)
        @person.update!(manager: manager)
        ctx = AuthorizationContext.new(user: mgr_user, tenant_user: tu, person: manager)
        result = Operations::Assessments::EvidenceList.call(
          context: ctx,
          params: { assignment_id: @assignment.id, capability_stable_id: @cap.stable_id }
        )
        assert_equal [ @evidence_id ], result[:evidence].map { |e| e[:evidence_id] }
      end
    end

    context "as the recorded reporting manager outside the line" do
      setup do
        @rater_user = create(:user)
        ActsAsTenant.with_tenant(@tenant) do
          @rater = create(:person, tenant: @tenant, email: @rater_user.email, name: "Rater")
          @rater_tu = create(:tenant_user, tenant: @tenant, user: @rater_user, person: @rater, role: :member)
          create(:recorded_reporting_manager, tenant: @tenant, person_id: @person.id,
            framework_id: @assignment.framework_id, manager_id: @rater.id)
        end
      end

      should "list them" do
        result = call_as_rater
        assert_equal [ @evidence_id ], result[:evidence].map { |e| e[:evidence_id] }
      end

      should "refuse once they have left" do
        ActsAsTenant.with_tenant(@tenant) { @rater.update!(status: "inactive") }
        assert_raises(Pundit::NotAuthorizedError) { call_as_rater }
      end
    end
  end

  private

  def call_as_rater
    ActsAsTenant.with_tenant(@tenant) do
      ctx = AuthorizationContext.new(user: @rater_user, tenant_user: @rater_tu, person: @rater)
      Operations::Assessments::EvidenceList.call(
        context: ctx,
        params: { assignment_id: @assignment.id, capability_stable_id: @cap.stable_id }
      )
    end
  end
end
