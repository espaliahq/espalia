# frozen_string_literal: true

require "test_helper"

class Operations::Integrations::HrisSyncIssuesTest < ActiveSupport::TestCase
  include OrgGraphFixture
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
      @member = create(:tenant_user, tenant: @tenant, role: :member)
      @org = build_org_graph(@tenant)
      HrisSyncIssue.create!(provider: "hibob", kind: "in_structure", unit_id: @org[:payments], parent_id: @org[:checkout],
                            structure_unit_id: @org[:engineering], first_seen_on: Date.new(2026, 11, 2), last_seen_on: Date.new(2026, 11, 9))
    end
  end

  def call(tenant_user: @admin)
    ActsAsTenant.with_tenant(@tenant) do
      Operations::Integrations::HrisSyncIssues.call(
        context: AuthorizationContext.new(user: tenant_user.user, tenant_user: tenant_user, person: nil), params: {}
      )
    end
  end

  should "name each issue's units by id and name, with the days a sync read it" do
    assert_equal [ { kind: "in_structure", provider: "hibob",
                     unit_id: @org[:payments], unit_name: "Payments",
                     parent_id: @org[:checkout], parent_name: "Checkout",
                     structure_unit_id: @org[:engineering], structure_unit_name: "Engineering",
                     first_seen_on: "2026-11-02", last_seen_on: "2026-11-09" } ], call[:issues]
  end

  should "hold no leavings_held while the HRIS sync is not configured, as no sync will let them through" do
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40, today: Date.new(2026, 12, 1))
    end

    assert_nil call[:leavings_held]
  end

  should "name each refused field by its setting, id and label, never a value" do
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.create!(provider: "hibob", kind: "refused_field", setting: "fact:country", field_id: "payroll.salary.base",
                            field_label: "Salary", first_seen_on: Date.new(2026, 12, 1), last_seen_on: Date.new(2026, 12, 8))
    end

    assert_equal [ { setting: "Site's country", field_id: "payroll.salary.base", field_label: "Salary",
                     first_seen_on: "2026-12-01", last_seen_on: "2026-12-08" } ], call[:refused_fields]
    assert_equal 1, call[:issues].size
  end

  should "say nothing of a refusal while the HRIS is not configured" do
    assert_nil call[:sync_refused]
  end

  context "for a tenant whose HRIS is configured" do
    setup do
      @tenant.update!(hris_config: build(:tenant, :with_hibob_config).hris_config, hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                      org_graph_people_projected_at: Time.current)
      @tenant.hris_config.last_synced_at = 1.week.ago
      @tenant.save!
    end

    should "say what the absence brake held, by counts alone, with what to do" do
      issue = ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40, today: Date.new(2026, 12, 1))
      end

      assert_equal({ would_leave: 7, missing: 4, inactive: 3, employed: 40, provider: "hibob",
                     first_seen_on: "2026-12-01", last_seen_on: "2026-12-01", message: issue.leavings_held_message },
                   call[:leavings_held])
      assert_equal [ "in_structure" ], call[:issues].map { it[:kind] }
    end

    should "hold no leavings_held while the brake holds nothing" do
      assert_nil call[:leavings_held]
    end

    should "carry the HRIS page's notice and its runbooks while the Org Graph does not feed Person Development" do
      refusal = Hris::SyncRefused.for(@tenant)

      assert_equal({ message: refusal.message, runbooks: [ Hris::SyncRefused::PERSON_DEVELOPMENT_RUNBOOK ] }, call[:sync_refused])
      assert_includes refusal.message, Hris::SyncRefused::PERSON_DEVELOPMENT_RUNBOOK
    end

    should "say nothing of a refusal once the tenant is fed" do
      @tenant.update!(person_development_fed_at: Time.current)

      assert_nil call[:sync_refused]
    end

    should "name only the people runbook for a fed tenant whose people the Org Graph does not hold" do
      @tenant.update!(person_development_fed_at: Time.current, org_graph_people_projected_at: nil)

      assert_equal [ Hris::SyncRefused::PEOPLE_RUNBOOK ], call[:sync_refused][:runbooks]
      assert_includes call[:sync_refused][:message], Hris::SyncRefused::PEOPLE_RUNBOOK
    end
  end

  should "name each person whose sign-in waits to be settled, by id and name only" do
    login = create(:user, email: "first@example.com")
    create(:user, email: "renamed@example.com")
    person = ActsAsTenant.with_tenant(@tenant) do
      create(:person, tenant: @tenant, name: "Pat Example", email: "first@example.com").tap do |person|
        create(:tenant_user, tenant: @tenant, user: login, person:)
        travel_to(Date.new(2026, 11, 2)) { person.update!(email: "renamed@example.com") }
      end
    end

    assert_equal [ { person_id: person.id, person_name: "Pat Example", first_seen_on: "2026-11-02", last_seen_on: "2026-11-02" } ],
                 call[:sign_ins]
  end

  should "refuse a member who is not an admin" do
    assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: @member) }
  end

  should "show nothing of another tenant's issues" do
    other = create(:tenant)
    admin = ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, role: :admin) }

    result = ActsAsTenant.with_tenant(other) do
      Operations::Integrations::HrisSyncIssues.call(
        context: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil), params: {}
      )
    end

    assert_empty result[:issues]
    assert_empty result[:sign_ins]
  end
end
