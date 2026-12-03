# frozen_string_literal: true

require "test_helper"

# Every assigned, active person's recorded reporting manager matches the
# manager on their row, once the date of each change has come and a sweep
# has run. The query groups any person whose two differ by the reason the
# feed would give; the same query is read in production before a deploy.
class RecordedManagerFollowsTheLineTest < ActiveSupport::TestCase
  DIFFERING = <<~SQL.squish
    SELECT reason, count(*) FROM (
      SELECT CASE
        WHEN t.person_development_fed_at IS NULL THEN 'tenant_not_fed'
        WHEN p.hris_source IS NULL THEN 'espalia_held'
        WHEN a.framework_id IS DISTINCT FROM (SELECT fs.framework_id FROM framework_states fs WHERE fs.tenant_id = a.tenant_id ORDER BY fs.id LIMIT 1) THEN 'outside_mapped_framework'
        WHEN p.manager_id IS NULL THEN 'live_none_recorded_kept'
        ELSE 'awaiting_date_or_sweep'
      END AS reason
      FROM person_framework_assignments a
      JOIN people p ON p.id = a.person_id AND p.tenant_id = a.tenant_id
      JOIN tenants t ON t.id = a.tenant_id
      LEFT JOIN recorded_reporting_managers r ON r.tenant_id = a.tenant_id AND r.person_id = a.person_id AND r.framework_id = a.framework_id
      WHERE p.status = 'active' AND p.forgotten_at IS NULL AND r.manager_id IS DISTINCT FROM p.manager_id
    ) x GROUP BY reason ORDER BY reason
  SQL

  HIBOB = { provider: "hibob", effective_on: "2026-02-01" }.freeze
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current)
    @tenant.claim_hris_facts!
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @development = PersonDevelopment::CommandHandler.new
    as_tenant do
      @framework = create(:framework_state)
      role = create(:framework_role, code: "E", name: "Software Engineer")
      @e5 = create(:framework_level, role_id: role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
      @other = create(:framework_state)
      designer = create(:framework_role, code: "D", name: "Designer")
      @d1 = create(:framework_level, role_id: designer.role_id, ordinal: 1, code: "D1", title: "Designer")

      @lead, @next, @former = %w[lead next former].map do |id|
        create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-#{id}").tap do
          @people.record_person(it.id, **HIBOB, employment_status: "employed")
        end
      end
      @ada = hris_held("ada")
      @eve = hris_held("eve")
      @fay = hris_held("fay")
      @carol = espalia_held(manager_id: @lead.id)
      @dee = espalia_held(manager_id: @lead.id)

      assign(@ada, @framework, @e5)
      assign(@ada, @other, @d1, manager: @former)
      assign(@eve, @framework, @e5)
      assign(@fay, @framework, @e5, manager: nil)
      assign(@carol, @framework, @e5, manager: @former)
      assign(@dee, @framework, @e5)
      @people.change_manager(@dee.id, nil, **ESPALIA)
    end
    @tenant.update!(person_development_fed_at: Time.current)
    as_tenant do
      @people.change_manager(@eve.id, @next.id, provider: "hibob", effective_on: (Date.current + 10).iso8601)
    end
  end

  should "find every recorded manager matching the row after the date and one sweep, and a second sweep does nothing" do
    assert_equal({ "awaiting_date_or_sweep" => 2, "espalia_held" => 2, "outside_mapped_framework" => 1 }, differing)

    travel_to(Date.current + 10) do
      assert_equal({ @tenant.id => { record_manager: 4, clear_manager: 1 } }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
      assert_empty differing
      assert_equal({ @tenant.id => {} }, OrgGraph::PersonDevelopmentDailySweepJob.perform_now)
    end
  end

  private

  def differing = ActsAsTenant.without_tenant { ActiveRecord::Base.connection.select_rows(DIFFERING).to_h }

  def hris_held(id)
    create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-#{id}").tap do
      @people.record_person(it.id, **HIBOB, employment_status: "employed", title: "Software Engineer", level: "5", manager_id: @lead.id)
    end
  end

  def espalia_held(manager_id:)
    create(:person, tenant: @tenant, hris_source: nil).tap do
      @people.record_person(it.id, **ESPALIA, employment_status: "employed", manager_id:)
    end
  end

  def assign(person, framework, level, manager: @lead)
    @development.assign_to_framework(person.id, framework.framework_id, level.role_id, level.level_id)
    @development.record_reporting_manager(person.id, framework.framework_id, manager.id) if manager
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
