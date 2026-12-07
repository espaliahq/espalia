# frozen_string_literal: true

require "test_helper"
require_relative "../support/recorded_manager_helpers"

class AssessmentPolicyTest < ActiveSupport::TestCase
  include RecordedManagerHelpers

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant, name: "Developer")
      @manager = create(:person, tenant: @tenant, name: "Manager")
      @person.update!(manager: @manager)

      @framework = create(:framework_state, name: "Test Framework")
      @assignment = create(:person_framework_assignment,
                           tenant: @tenant,
                           person_id: @person.id,
                           framework_id: @framework.framework_id)
    end
  end

  context "as the assigned person" do
    setup do
      @user = create(:user)
      @tenant_user = ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: @user, person: @person)
      end
      @ctx = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @person)
    end

    should "allow show" do
      assert policy.show?
    end

    should "not read the reasons written about them on lifecycle events" do
      refute policy.view_lifecycle_reasons?
    end

    should "allow matrix" do
      assert policy.matrix?
    end

    should "allow create_self_rating" do
      assert policy.create_self_rating?
    end

    should "deny create_manager_rating" do
      assert_not policy.create_manager_rating?
    end

    should "deny start_alignment (assessee can never start alignment)" do
      assert_not policy.start_alignment?
    end
  end

  context "as the person's manager" do
    setup do
      @user = create(:user)
      @tenant_user = ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: @user, person: @manager)
      end
      @ctx = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @manager)
    end

    should "allow show" do
      assert policy.show?
    end

    should "read the reasons on lifecycle events" do
      assert policy.view_lifecycle_reasons?
    end

    should "allow create_manager_rating" do
      assert policy.create_manager_rating?
    end

    should "deny create_self_rating" do
      assert_not policy.create_self_rating?
    end

    should "be a rating_participant" do
      assert policy.rating_participant?
    end
  end

  context "as a skip-level manager (manager's manager)" do
    setup do
      @user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        @grand_manager = create(:person, tenant: @tenant, name: "Grand Manager")
        @manager.update!(manager: @grand_manager)
        @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: @grand_manager)
      end
      @ctx = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @grand_manager)
    end

    should "allow show" do
      assert policy.show?
    end

    should "read the reasons on lifecycle events" do
      assert policy.view_lifecycle_reasons?
    end

    should "allow matrix and scoring" do
      assert policy.matrix?
      assert policy.scoring?
    end

    should "deny create_self_rating" do
      assert_not policy.create_self_rating?
    end

    should "deny create_manager_rating (view-only, rating stays with the reporting manager)" do
      assert_not policy.create_manager_rating?
    end

    should "deny create_alignment_rating" do
      assert_not policy.create_alignment_rating?
    end

    should "deny start_alignment" do
      assert_not policy.start_alignment?
    end

    should "allow delegate_manager_rating (ancestor may set up a delegation)" do
      assert policy.delegate_manager_rating?
    end

    should "not be a rating_participant (view-only hero copy)" do
      assert_not policy.rating_participant?
    end
  end

  context "as a tenant admin outside the manager chain" do
    setup do
      @user = create(:user)
      ActsAsTenant.with_tenant(@tenant) do
        @admin_person = create(:person, tenant: @tenant, name: "HR Admin")
        @tenant_user = create(:tenant_user, tenant: @tenant, user: @user,
                              person: @admin_person, role: :admin)
      end
      @ctx = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @admin_person)
    end

    should "allow show, matrix and scoring (read-only HR view)" do
      assert policy.show?
      assert policy.matrix?
      assert policy.scoring?
    end

    should "deny all rating and alignment authority" do
      assert_not policy.create_self_rating?
      assert_not policy.create_manager_rating?
      assert_not policy.create_alignment_rating?
      assert_not policy.start_alignment?
      assert_not policy.complete_alignment?
      assert_not policy.reopen_alignment?
    end

    should "not be a rating_participant (view-only hero copy)" do
      assert_not policy.rating_participant?
    end
  end

  context "as a global admin outside the tenant's manager chain" do
    setup do
      @user = create(:user, global_admin: true)
      ActsAsTenant.with_tenant(@tenant) do
        @admin_person = create(:person, tenant: @tenant, name: "Platform Admin")
        @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: @admin_person)
      end
      @ctx = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @admin_person)
    end

    should "allow show" do
      assert policy.show?
    end

    should "deny rating authority" do
      assert_not policy.create_self_rating?
      assert_not policy.create_manager_rating?
    end
  end

  context "as an unrelated person" do
    setup do
      @user = create(:user)
      @other_person = ActsAsTenant.with_tenant(@tenant) do
        p = create(:person, tenant: @tenant, name: "Other")
        @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: p)
        p
      end
      @ctx = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: @other_person)
    end

    should "deny show" do
      assert_not policy.show?
    end

    should "deny create_self_rating" do
      assert_not policy.create_self_rating?
    end

    should "deny create_manager_rating" do
      assert_not policy.create_manager_rating?
    end

    should "deny create_alignment_rating" do
      assert_not policy.create_alignment_rating?
    end

    should "deny view_alignment" do
      assert_not policy.view_alignment?
    end

    should "deny start_alignment" do
      assert_not policy.start_alignment?
    end
  end

  context "with no person linked" do
    setup do
      @user = create(:user)
      @tenant_user = ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: @user)
      end
      @ctx = AuthorizationContext.new(user: @user, tenant_user: @tenant_user, person: nil)
    end

    should "deny all actions" do
      assert_not policy.index?
      assert_not policy.show?
      assert_not policy.create_self_rating?
      assert_not policy.create_manager_rating?
      assert_not policy.create_alignment_rating?
      assert_not policy.view_alignment?
      assert_not policy.start_alignment?
    end
  end

  context "with the assessment recorded as having no manager while the row names one" do
    setup do
      record_manager(@person, @framework.framework_id, nil)
      @ctx = manager_context
    end

    should "give the row's manager no single-manager right" do
      assert_not policy.create_manager_rating?
      assert_not policy.rating_participant?
      assert_not policy.start_exploration?
      assert_not policy.close_exploration?
    end

    should "give the row's manager no alignment right at any step" do
      { "started" => :start_alignment?, "aligning" => :complete_alignment?, "aligned" => :reopen_alignment? }.each do |status, check|
        enroll(status)

        assert_not policy.public_send(check), "#{check} at #{status}"
        assert_not policy.create_alignment_rating?, "create_alignment_rating? at #{status}" if status == "aligning"
      end
    end

    should "leave the row's manager every read their report has, as their line" do
      enroll("aligning")

      assert policy.show?
      assert policy.matrix?
      assert policy.view_alignment?
      assert policy.view_lifecycle_reasons?
      assert policy.delegate_manager_rating?
    end

    should "let the row's manager, in the live management line, view the assessment but not rate it or start alignment" do
      enroll("started")

      assert policy.show?
      assert policy.matrix?
      assert_not policy.create_manager_rating?
      assert_not policy.start_alignment?
    end

    should "leave a skip-level manager every read their report has" do
      @ctx = skip_level_context
      enroll("aligning")

      assert policy.show?
      assert policy.view_alignment?
      assert_not policy.create_manager_rating?
    end

    should "refuse the row's manager while a rebuild has dropped every row" do
      ActsAsTenant.with_tenant(@tenant) { RecordedReportingManager.delete_all }

      assert_not policy.create_manager_rating?
    end

    should "give the right back once a manager is recorded again" do
      record_manager(@person, @framework.framework_id, @manager)
      enroll("started")

      assert policy.create_manager_rating?
      assert policy.start_alignment?
    end
  end

  context "with the row's manager recorded as the manager" do
    setup do
      record_manager(@person, @framework.framework_id, @manager)
      @ctx = manager_context
    end

    should "rate and start alignment" do
      enroll("started")

      assert policy.create_manager_rating?
      assert policy.start_alignment?
    end

    should "keep the right while a rebuild has dropped the row" do
      ActsAsTenant.with_tenant(@tenant) { RecordedReportingManager.delete_all }
      enroll("started")

      assert policy.create_manager_rating?
      assert policy.start_alignment?
    end
  end

  context "with nothing ever recorded" do
    setup { @ctx = manager_context }

    should "give the row's manager the manager right" do
      enroll("started")

      assert policy.create_manager_rating?
      assert policy.start_alignment?
    end
  end

  # ── Cycle-state-aware predicates ──
  #
  # create_self_rating?, create_manager_rating?, create_alignment_rating?,
  # view_alignment?, and start_alignment? all depend on the participant's
  # status in the current open cycle. These contexts cover the lifecycle.

  context "as the recorded reporting manager outside the live line" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @rater = create(:person, tenant: @tenant, name: "Rater")
        create(:recorded_reporting_manager, tenant: @tenant, person_id: @person.id,
          framework_id: @framework.framework_id, manager_id: @rater.id)
        cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework.framework_id)
        create(:assessment_cycle_enrollment, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "enrolled")
        create(:assessment_cycle_progress, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "started", started_at: Time.current)
        user = create(:user)
        tu = create(:tenant_user, tenant: @tenant, user: user, person: @rater)
        @ctx = AuthorizationContext.new(user: user, tenant_user: tu, person: @rater)
      end
    end

    should "open, rate, start alignment and read lifecycle reasons" do
      assert policy.show?
      assert policy.create_manager_rating?
      assert policy.start_alignment?
      assert policy.view_lifecycle_reasons?
    end

    should "hold none of these once they have left" do
      ActsAsTenant.with_tenant(@tenant) { @rater.update!(status: "inactive") }

      assert_not policy.show?
      assert_not policy.create_manager_rating?
      assert_not policy.start_alignment?
      assert_not policy.view_lifecycle_reasons?
    end

    should "hold none of these once forgotten" do
      ActsAsTenant.with_tenant(@tenant) do
        @rater.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
      end

      assert_not policy.show?
      assert_not policy.create_manager_rating?
      assert_not policy.start_alignment?
      assert_not policy.view_lifecycle_reasons?
    end
  end

  context "with an open cycle in :enrolled state (no ratings yet)" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework.framework_id)
        create(:assessment_cycle_enrollment, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "enrolled")
      end
    end

    should "deny manager start_alignment until at least one rating exists" do
      assert_not AssessmentPolicy.new(manager_context, @assignment).start_alignment?
    end
  end

  context "with an open cycle in :started state" do
    setup do
      @cycle = ActsAsTenant.with_tenant(@tenant) do
        cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework.framework_id)
        create(:assessment_cycle_enrollment, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "enrolled")
        create(:assessment_cycle_progress, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "started", started_at: Time.current)
        cycle
      end
      @manager_ctx = manager_context
    end

    should "allow manager to start alignment" do
      assert AssessmentPolicy.new(@manager_ctx, @assignment).start_alignment?
    end

    should "deny assessee from starting alignment" do
      assert_not AssessmentPolicy.new(assessee_context, @assignment).start_alignment?
    end

    should "allow assessee to record self ratings (not yet frozen)" do
      assert AssessmentPolicy.new(assessee_context, @assignment).create_self_rating?
    end

    should "deny alignment ratings before alignment is started" do
      assert_not AssessmentPolicy.new(@manager_ctx, @assignment).create_alignment_rating?
      assert_not AssessmentPolicy.new(assessee_context, @assignment).create_alignment_rating?
    end

    should "deny view_alignment for both parties before alignment starts" do
      assert_not AssessmentPolicy.new(@manager_ctx, @assignment).view_alignment?
      assert_not AssessmentPolicy.new(assessee_context, @assignment).view_alignment?
    end
  end

  context "with an open cycle in :aligning state" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework.framework_id)
        create(:assessment_cycle_enrollment, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "enrolled")
        create(:assessment_cycle_progress, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "aligning", started_at: 1.day.ago,
          alignment_started_at: Time.current, alignment_started_by_id: @manager.id)
      end
    end

    # Freeze is per cell (ADR-22): home alignment freezes the cells the home
    # role reads, which the rating Operations refuse; the participation
    # still takes ratings on the cells a lens adds.
    should "leave the per-cell freeze to the rating Operations" do
      assert AssessmentPolicy.new(assessee_context, @assignment).create_self_rating?
      assert AssessmentPolicy.new(manager_context, @assignment).create_manager_rating?
    end

    should "allow alignment ratings from both parties" do
      assert AssessmentPolicy.new(assessee_context, @assignment).create_alignment_rating?
      assert AssessmentPolicy.new(manager_context, @assignment).create_alignment_rating?
    end

    should "deny start_alignment (already started)" do
      assert_not AssessmentPolicy.new(manager_context, @assignment).start_alignment?
    end

    should "allow manager to complete alignment" do
      assert AssessmentPolicy.new(manager_context, @assignment).complete_alignment?
    end

    should "deny assessee from completing alignment" do
      assert_not AssessmentPolicy.new(assessee_context, @assignment).complete_alignment?
    end

    should "deny reopen_alignment (not yet completed)" do
      assert_not AssessmentPolicy.new(manager_context, @assignment).reopen_alignment?
    end

    should "allow view_alignment for both parties" do
      assert AssessmentPolicy.new(manager_context, @assignment).view_alignment?
      assert AssessmentPolicy.new(assessee_context, @assignment).view_alignment?
    end

    should "allow skip-level manager to view alignment but never record or complete it" do
      ctx = skip_level_context
      assert AssessmentPolicy.new(ctx, @assignment).view_alignment?
      assert_not AssessmentPolicy.new(ctx, @assignment).create_alignment_rating?
      assert_not AssessmentPolicy.new(ctx, @assignment).complete_alignment?
    end
  end

  context "with an open cycle in :aligned state" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework.framework_id)
        create(:assessment_cycle_enrollment, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "enrolled")
        create(:assessment_cycle_progress, tenant: @tenant, cycle: cycle,
          person_id: @person.id, status: "aligned", started_at: 1.day.ago,
          aligned_at: Time.current)
      end
    end

    should "leave the per-cell freeze to the rating Operations" do
      assert AssessmentPolicy.new(assessee_context, @assignment).create_self_rating?
      assert AssessmentPolicy.new(manager_context, @assignment).create_manager_rating?
    end

    should "deny alignment ratings (alignment is complete)" do
      assert_not AssessmentPolicy.new(assessee_context, @assignment).create_alignment_rating?
      assert_not AssessmentPolicy.new(manager_context, @assignment).create_alignment_rating?
    end

    should "still view_alignment after completion (aligned values are the canonical view)" do
      assert AssessmentPolicy.new(assessee_context, @assignment).view_alignment?
      assert AssessmentPolicy.new(manager_context, @assignment).view_alignment?
    end

    should "deny start_alignment" do
      assert_not AssessmentPolicy.new(manager_context, @assignment).start_alignment?
    end

    should "deny complete_alignment (already completed)" do
      assert_not AssessmentPolicy.new(manager_context, @assignment).complete_alignment?
    end

    should "allow manager to reopen alignment" do
      assert AssessmentPolicy.new(manager_context, @assignment).reopen_alignment?
    end

    should "deny assessee from reopening alignment" do
      assert_not AssessmentPolicy.new(assessee_context, @assignment).reopen_alignment?
    end
  end

  private

  def policy
    AssessmentPolicy.new(@ctx, @assignment)
  end

  def enroll(status)
    ActsAsTenant.with_tenant(@tenant) do
      AssessmentCycleProgress.where(person_id: @person.id).delete_all
      AssessmentCycleEnrollment.where(person_id: @person.id).delete_all
      AssessmentCycle.where(framework_id: @framework.framework_id).delete_all
      cycle = create(:assessment_cycle, tenant: @tenant, framework_id: @framework.framework_id)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: cycle, person_id: @person.id, status: "enrolled")
      create(:assessment_cycle_progress, tenant: @tenant, cycle: cycle, person_id: @person.id,
        status: status, started_at: Time.current)
    end
  end

  def assessee_context
    user = create(:user)
    tu = ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: user, person: @person)
    end
    AuthorizationContext.new(user: user, tenant_user: tu, person: @person)
  end

  def manager_context
    user = create(:user)
    tu = ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: user, person: @manager)
    end
    AuthorizationContext.new(user: user, tenant_user: tu, person: @manager)
  end

  def skip_level_context
    user = create(:user)
    grand_manager = nil
    tu = ActsAsTenant.with_tenant(@tenant) do
      grand_manager = create(:person, tenant: @tenant, name: "Grand Manager")
      @manager.update!(manager: grand_manager)
      create(:tenant_user, tenant: @tenant, user: user, person: grand_manager)
    end
    AuthorizationContext.new(user: user, tenant_user: tu, person: grand_manager)
  end
end
