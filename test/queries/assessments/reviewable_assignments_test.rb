# frozen_string_literal: true

require "test_helper"

class Assessments::ReviewableAssignmentsTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @manager = create(:person, tenant: @tenant)
      @report = create(:person, tenant: @tenant, manager: @manager)
      @skip = create(:person, tenant: @tenant, manager: @report)
      @seconded = create(:person, tenant: @tenant)

      @framework_id = SecureRandom.uuid_v7
      [ @report, @skip, @seconded ].each do |person|
        create(:person_framework_assignment, tenant: @tenant, person_id: person.id, framework_id: @framework_id)
      end
      create(:manager_assessment_delegation, tenant: @tenant, person_id: @seconded.id, framework_id: @framework_id,
        delegate_person_id: @manager.id, granted_by_id: create(:person, tenant: @tenant).id, status: "active")
    end
  end

  should "list a direct report, a delegated report and a skip-level report" do
    assert_equal [ @report.id, @seconded.id ].sort, team_person_ids.sort
    assert_equal [ @skip.id ], skip_level_person_ids
  end

  should "leave a forgotten person out of both lists" do
    [ @report, @skip, @seconded ].each { |person| forget!(person) }

    assert_empty team_person_ids
    assert_empty skip_level_person_ids
  end

  private

  def team_person_ids = in_tenant { query.team.map(&:person_id) }

  def skip_level_person_ids = in_tenant { query.skip_level.map(&:person_id) }

  def query = Assessments::ReviewableAssignments.new(@manager)

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def forget!(person)
    person.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
  end
end
