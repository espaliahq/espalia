# frozen_string_literal: true

require "test_helper"

class AssessmentNavLinkTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      manager = create(:person, tenant: @tenant, email: @user.email)
      create(:tenant_user, tenant: @tenant, user: @user, person: manager)

      cycle = create(:assessment_cycle, tenant: @tenant, status: "open")
      @own = create(:person_framework_assignment, tenant: @tenant, person_id: manager.id,
        framework_id: cycle.framework_id)
      create(:assessment_cycle_enrollment, tenant: @tenant, cycle: cycle, person_id: manager.id, status: "enrolled")

      @report = create(:person, tenant: @tenant, manager: manager)
      create(:person_framework_assignment, tenant: @tenant, person_id: @report.id, framework_id: cycle.framework_id)
    end
    sign_in @user
  end

  should "lead a manager with a report's assessment to the index" do
    get root_path

    assert_select "nav a[href='/assessments']", text: "Assessments"
  end

  should "lead a skip-level manager with a report's assessment to the index" do
    skip_level_user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      skip_level = create(:person, tenant: @tenant, email: skip_level_user.email)
      create(:tenant_user, tenant: @tenant, user: skip_level_user, person: skip_level)
      @report.manager.update!(manager: skip_level)
      @own.destroy!
    end
    sign_in skip_level_user

    get root_path

    assert_select "nav a[href='/assessments']", text: "Assessments"
  end

  should "lead straight to the manager's own assessment once their only report is forgotten" do
    @report.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

    get root_path

    assert_select "nav a[href='/assessments/#{@own.id}']", text: "Assessment"
  end
end
