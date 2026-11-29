# frozen_string_literal: true

require "test_helper"

class AssessmentCycles::EvidenceReportsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @framework_id = SecureRandom.uuid_v7
      @role = create(:framework_role, name: "Engineer")
      @this_month = Time.current.beginning_of_month
      @last_month = @this_month.prev_month
      @cycle = create(:assessment_cycle,
        tenant: @tenant, name: "Q1 2026", framework_id: @framework_id,
        opened_at: @last_month)

      @manager_user = create(:user, password: "password123")
      @manager = create(:person,
        tenant: @tenant, email: @manager_user.email, name: "Manager")
      create(:tenant_user,
        tenant: @tenant, user: @manager_user, person: @manager, role: :member)
      @report = create(:person, tenant: @tenant, name: "Report", manager: @manager)
      enroll(@report)

      @other_manager = create(:person, tenant: @tenant, name: "Other Manager")
      other = create(:person, tenant: @tenant, name: "Other", manager: @other_manager)
      enroll(other)

      author = create(:person, tenant: @tenant, name: "Author")
      create(:evidence_item, with_link: false,
        tenant: @tenant, author: author, person_id: @report.id,
        framework_id: @framework_id, cycle_id: @cycle.cycle_id,
        content: "Private feedback content")
      create(:evidence_item, with_link: false,
        tenant: @tenant, author: author, person_id: other.id,
        framework_id: @framework_id, cycle_id: @cycle.cycle_id,
        recorded_at: @last_month + 1.day)
      requested = create(:evidence_item, with_link: false,
        tenant: @tenant, author: author, person_id: @report.id,
        framework_id: @framework_id, cycle_id: @cycle.cycle_id)
      create(:evidence_request,
        tenant: @tenant, requester: @manager, requestee: author,
        person_id: @report.id, framework_id: @framework_id,
        cycle_id: @cycle.cycle_id, status: "responded",
        evidence_id: requested.id, requested_at: 1.minute.ago)

      @admin_user = create(:user, password: "password123")
      admin = create(:person,
        tenant: @tenant, email: @admin_user.email, name: "Admin")
      create(:tenant_user,
        tenant: @tenant, user: @admin_user, person: admin, role: :admin)

      @outsider_user = create(:user, password: "password123")
      outsider = create(:person,
        tenant: @tenant, email: @outsider_user.email, name: "Outsider")
      create(:tenant_user,
        tenant: @tenant, user: @outsider_user, person: outsider, role: :member)
    end
  end

  context "GET /assessment_cycles/:id/evidence" do
    should "render scoped feedback coverage for a manager without private content" do
      sign_in @manager_user
      get evidence_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, "feedback &amp; evidence"
      assert_includes response.body, "Feedback provided"
      assert_includes response.body, "Proactive"
      assert_includes response.body, "Manager"
      assert_not_includes response.body, "Other Manager"
      assert_not_includes response.body, "Private feedback content"
    end

    should "render whole-cycle coverage for an admin" do
      sign_in @admin_user
      get evidence_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, "Other Manager"
    end

    should "leave a former member out of every figure but the head count, and say so" do
      ActsAsTenant.with_tenant(@tenant) do
        Person.find_by!(name: "Other").update_columns(
          name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
      end
      sign_in @admin_user
      get evidence_assessment_cycle_path(@cycle)

      assert_response :success
      assert_includes response.body, "2 participants"
      assert_includes response.body, "1 of 1 participants have feedback"
      assert_includes response.body, "Former members count in the 2 participants, and in no other figure."
    end

    should "honour the role grouping" do
      sign_in @admin_user
      get evidence_assessment_cycle_path(@cycle, group: "role")

      assert_response :success
      assert_includes response.body, "Engineer"
      assert_includes response.body, "Feedback and evidence coverage by role"
    end

    should "narrow the report to one month of the cycle" do
      sign_in @admin_user
      get evidence_assessment_cycle_path(@cycle, group: "role", month: @last_month.strftime("%Y-%m"))

      assert_response :success
      assert_includes response.body, "Feedback recorded and requests sent in #{@last_month.strftime("%B %Y")}"
      assert_includes response.body, "1 of 2 participants have feedback"
      assert_select "option[value=?][selected]", @last_month.strftime("%Y-%m"),
        text: @last_month.strftime("%B %Y")
      # Switching the grouping keeps the month.
      assert_includes response.body,
        evidence_assessment_cycle_path(@cycle, group: "level", month: @last_month.strftime("%Y-%m"))
    end

    should "offer every month the cycle spans and fall back to the whole cycle for an unknown month" do
      sign_in @admin_user
      get evidence_assessment_cycle_path(@cycle, month: "1999-01")

      assert_response :success
      assert_select "option[value=''][selected]", text: "Whole cycle"
      assert_includes response.body, "1999-01 isn&#39;t a month of this cycle, so the whole cycle is shown."
      assert_includes response.body, @this_month.strftime("%B %Y")
      assert_includes response.body, @last_month.strftime("%B %Y")
      assert_includes response.body, "2 of 2 participants have feedback"
    end

    should "offer an admin the month's feedback as a CSV download" do
      sign_in @admin_user
      month = @last_month.strftime("%Y-%m")
      get evidence_assessment_cycle_path(@cycle, month: month)

      assert_select "a[href=?][data-turbo=false]",
        tenant_feedback_exports_path(format: :csv, cycle_id: @cycle.cycle_id, month: month),
        text: "Download CSV"
    end

    should "say the CSV covers every participant when the report is narrowed to the admin's org" do
      sign_in @admin_user
      get evidence_assessment_cycle_path(@cycle, scope: "mine")

      assert_select "a[href=?]", tenant_feedback_exports_path(format: :csv, cycle_id: @cycle.cycle_id),
        text: "Download CSV (all participants)"
    end

    should "not offer a manager the CSV download" do
      sign_in @manager_user
      get evidence_assessment_cycle_path(@cycle)

      assert_response :success
      assert_select "a", text: "Download CSV", count: 0
    end

    should "narrow an admin to their own empty subtree" do
      sign_in @admin_user
      get evidence_assessment_cycle_path(@cycle, scope: "mine")

      assert_response :success
      assert_includes response.body, "No participants"
    end

    should "deny a member with no reports in the cycle" do
      sign_in @outsider_user
      get evidence_assessment_cycle_path(@cycle)

      assert_response :redirect
    end

    should "redirect unauthenticated users to sign in" do
      get evidence_assessment_cycle_path(@cycle)

      assert_redirected_to new_user_session_path
    end
  end

  private

  def enroll(person)
    create(:assessment_cycle_enrollment,
      tenant: @tenant, cycle: @cycle, person_id: person.id,
      role_id: @role.role_id, level_ordinal: 2, enrolled_at: 1.day.ago)
  end

  def sign_in(user)
    post user_session_path,
      params: { user: { email: user.email, password: "password123" } }
  end
end
