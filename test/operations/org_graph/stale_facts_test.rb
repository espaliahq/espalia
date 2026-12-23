# frozen_string_literal: true

require "test_helper"

# The stale flags' read (#142), so MCP sees what the Units view flags.
class Operations::OrgGraph::StaleFactsTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @member = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
    end
  end

  def call(as: @admin, **params)
    ActsAsTenant.with_tenant(@tenant) do
      context = AuthorizationContext.new(user: as.user, tenant_user: as, person: as.person)
      Operations::OrgGraph::StaleFacts.call(context: context, params: params)
    end
  end

  def confirm_in_auckland(person_id, unit_id)
    @tenant.update!(time_zone: "Pacific/Auckland")
    day = Date.current + 1
    travel_to(day.to_time(:utc) + 20.hours) do
      ActsAsTenant.with_tenant(@tenant) do
        context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
        Operations::OrgGraph::ConfirmFact.call(context:, params: { person_id:, fact: "membership", unit_id: })
      end
    end
    travel_to(day.to_time(:utc) + 20.hours + 91.days)
    day + 1
  end

  should "date the last check on the tenant's day, as the confirmation does" do
    confirmed_on = confirm_in_auckland(@org[:cyril].id, @org[:checkout])

    row = call(person_ids: [ @org[:cyril].id ])[:stale].find { it[:unit_id] == @org[:checkout] }
    assert_equal confirmed_on, row[:last_checked_on]
  end

  should "return nothing within the threshold" do
    assert_equal({ stale: [] }, call(person_ids: [ @org[:cyril].id ]))
  end

  should "return a stale membership with ids only, and drop it once confirmed" do
    travel 91.days

    rows = call(person_ids: [ @org[:cyril].id ])[:stale]
    assert_includes rows, { person_id: @org[:cyril].id, fact: "membership", unit_id: @org[:checkout],
                            last_checked_on: 91.days.ago.to_date, checked_by_id: nil }

    ActsAsTenant.with_tenant(@tenant) do
      context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
      Operations::OrgGraph::ConfirmFact.call(context:, params: { person_id: @org[:cyril].id, fact: "membership",
                                                                 unit_id: @org[:checkout] })
    end
    assert_not(call(person_ids: [ @org[:cyril].id ])[:stale].any? { it[:unit_id] == @org[:checkout] })
  end

  should "look only at the people asked about" do
    travel 91.days

    assert_equal [ @org[:cyril].id ], call(person_ids: [ @org[:cyril].id ])[:stale].map { it[:person_id] }.uniq
  end

  should "read for an Org Graph editor, and refuse a member who holds no grant" do
    ActsAsTenant.with_tenant(@tenant) { @member.update!(org_graph_editor: true) }
    assert_equal({ stale: [] }, call(as: @member, person_ids: [ @org[:cyril].id ]))

    ActsAsTenant.with_tenant(@tenant) { @member.update!(org_graph_editor: false) }
    assert_raises(Pundit::NotAuthorizedError) { call(as: @member, person_ids: [ @org[:cyril].id ]) }
  end
end
