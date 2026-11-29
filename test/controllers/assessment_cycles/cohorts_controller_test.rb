# frozen_string_literal: true

require "test_helper"

class AssessmentCycles::CohortsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @framework_id = SecureRandom.uuid_v7
      @role = create(:framework_role, name: "Engineer")
      category = create(:framework_capability_category, framework_id: @framework_id)
      cap = create(:framework_capability, category_id: category.category_id)
      create(:framework_capability_role_binding, capability_id: cap.capability_id, role_id: @role.role_id)

      @cycle = create(:assessment_cycle, tenant: @tenant, name: "Q1 2026",
        framework_id: @framework_id, status: "open")

      # A manager with one enrolled report.
      @manager_user = create(:user, password: "password123")
      @manager = create(:person, tenant: @tenant, email: @manager_user.email, name: "Manager")
      create(:tenant_user, tenant: @tenant, user: @manager_user, person: @manager, role: :member)
      @report = create(:person, tenant: @tenant, name: "Report One", manager: @manager)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
        person_id: @report.id, role_id: @role.role_id, level_ordinal: 2, status: "enrolled")
      create(:assessment_cycle_progress, tenant: @tenant, cycle: @cycle,
        person_id: @report.id, status: "started")

      @admin_user = create(:user, password: "password123")
      admin = create(:person, tenant: @tenant, email: @admin_user.email, name: "Admin")
      create(:tenant_user, tenant: @tenant, user: @admin_user, person: admin, role: :admin)

      @outsider_user = create(:user, password: "password123")
      outsider = create(:person, tenant: @tenant, email: @outsider_user.email, name: "Outsider")
      create(:tenant_user, tenant: @tenant, user: @outsider_user, person: outsider, role: :member)
    end
  end

  context "GET /assessment_cycles/:id/cohort" do
    should "render the cohort view for a manager scoped to their subtree" do
      sign_in @manager_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, "cohort progress"
      assert_includes response.body, "Progress funnel"
      assert_includes response.body, "Report One"
      # Funnel bars expose full progressbar semantics for assistive tech (WCAG 4.1.2).
      assert_includes response.body, 'role="progressbar"'
      assert_includes response.body, "aria-valuenow"
      assert_includes response.body, "aria-valuemin"
      assert_includes response.body, "aria-valuemax"
      assert_includes response.body, "aria-label"
    end

    should "render the cohort view for an admin" do
      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, "Report One"
    end

    should "honour the role pivot" do
      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle, pivot: "role")

      assert_response :success
      assert_includes response.body, "Engineer"
    end

    should "deny a member with no reports in the cycle" do
      sign_in @outsider_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :redirect
    end

    should "redirect unauthenticated users to sign in" do
      get cohort_assessment_cycle_path(@cycle)
      assert_redirected_to new_user_session_path
    end
  end

  context "participant assessment links" do
    setup do
      @report_assignment = ActsAsTenant.with_tenant(@tenant) do
        create(:person_framework_assignment, tenant: @tenant,
          person_id: @report.id, framework_id: @framework_id,
          role_id: @role.role_id)
      end
    end

    should "link the participant name to their assessment for an admin" do
      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, assessment_path(@report_assignment)
    end

    should "link the participant name to their assessment for their manager" do
      sign_in @manager_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, assessment_path(@report_assignment)
    end

    should "render the name as plain text when the participant has no assignment" do
      path = assessment_path(@report_assignment)
      @report_assignment.destroy!

      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, "Report One"
      assert_not_includes response.body, path
    end

    should "show a forgotten participant as a former member, with no link and no progress, to the manager and an admin" do
      @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      [ @manager_user, @admin_user ].each do |user|
        sign_in user
        get cohort_assessment_cycle_path(@cycle)

        assert_response :success
        assert_not_includes response.body, assessment_path(@report_assignment)
        row = Nokogiri::HTML5(response.body).at_xpath("//span[normalize-space()='#{Person::FORMER_MEMBER}']/..")
        assert row, "no former member row"
        assert_no_match(/Self|Mgr|Started/, row.text)
        reset!
      end
    end

    should "keep a forgotten participant in the head count and out of every figure built from their progress" do
      @cycle.update_columns(planned_end_at: 1.day.ago)
      @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      page = Nokogiri::HTML5(response.body)
      assert_includes response.body, "1 enrolled"
      assert_includes response.body, "Nobody is flagged"
      assert_not_includes response.body, "at risk"
      assert_includes response.body, "Former members count toward the 1 enrolled, and not toward these figures."
      assert_equal [ "0 of 0 · 0%" ] * 3, page.css("[role='progressbar']").map { it.previous_element.css("span").last.text }
      group = page.at_xpath("//span[normalize-space()='1 person']/ancestor::div[2]")
      assert group, "no Breakdown row"
      assert_no_match(/Aligned|at risk/, group.text)
    end

    should "give a mixed group's figures over its remembered members only, and say over how many" do
      @cycle.update_columns(planned_end_at: 1.day.ago)
      gone = create(:person, tenant: @tenant, name: "Gone Report", manager: @manager)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: @cycle,
        person_id: gone.id, role_id: @role.role_id, level_ordinal: 2, status: "enrolled")
      create(:assessment_cycle_progress, :aligned, tenant: @tenant, cycle: @cycle, person_id: gone.id)
      gone.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      page = Nokogiri::HTML5(response.body)
      assert_includes response.body, "2 enrolled"
      assert_includes response.body, "1 participant is at risk"
      assert_includes page.at_css("[aria-label^='Aligned:']")["aria-label"], "Aligned: 0 of 1 (0%)"
      group = page.at_xpath("//span[normalize-space()='2 people']/ancestor::div[2]")
      assert_includes group.text, "Aligned 0% of 1"
      assert_includes group.text, "1 at risk"
    end
  end

  context "viewer scope" do
    should "default an admin to the whole cycle" do
      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, "Report One"
    end

    should "narrow an admin to their own subtree with ?scope=mine" do
      # The admin manages nobody here, so their subtree is empty — proving the
      # param flipped the scope (the whole-cycle participant drops out).
      sign_in @admin_user
      get cohort_assessment_cycle_path(@cycle, scope: "mine")

      assert_response :success
      assert_not_includes response.body, "Report One"
    end
  end

  context "while impersonating (admin's global privileges must not leak)" do
    should "deny the cohort when impersonating a plain member with no reports" do
      sign_in @admin_user
      impersonate(@outsider_user)

      get cohort_assessment_cycle_path(@cycle)
      # As the member, not the admin: no reports in the cycle → denied.
      assert_response :redirect
    end

    should "scope to the impersonated manager's subtree, not the whole cycle" do
      sign_in @admin_user
      impersonate(@manager_user)

      get cohort_assessment_cycle_path(@cycle)
      assert_response :success
      assert_includes response.body, "Report One"
    end
  end

  private

  def impersonate(user)
    tenant_user = ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by(user_id: user.id) }
    post impersonation_path, params: { tenant_user_id: tenant_user.id }
  end

  def sign_in(user)
    post user_session_path, params: { user: { email: user.email, password: "password123" } }
  end
end
