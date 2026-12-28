# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::PersonGetTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
      @editor = create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true)
    end
  end

  def call(as: @admin, **params)
    ActsAsTenant.with_tenant(@tenant) do
      Operations::OrgGraph::PersonGet.call(
        context: AuthorizationContext.new(user: as.user, tenant_user: as, person: nil), params:
      )
    end
  end

  should "return a person's teams, employment and history" do
    result = call(person_id: @org[:brook].id)

    assert_equal({ id: @org[:brook].id, name: "Brook Tamsin", status: "active", forgotten: false }, result[:person])
    checkout = result[:memberships].first
    assert_equal({ unit_id: @org[:checkout], unit_name: "Checkout", role: "Tech lead", allocation: 0.5,
                   provider: "espalia", stale: nil }, checkout.except(:since))
    assert_equal %w[level started], result[:employment].map { |fact| fact[:fact] }
    assert_includes result[:history].map { |change| change[:summary] }, "Joined Platform at 50%"
    assert result[:history].all? { |change| change[:learned_at].is_a?(String) && change.key?(:actor) }
  end

  context "upcoming_leaving" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @sam = create(:person, tenant: @tenant)
        handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        handler.record_person(@sam.id, provider: "espalia", effective_on: "2025-06-01", employment_status: "employed",
                                       started_on: "2025-06-01")
        handler.sync_person(@sam.id, provider: "espalia", effective_on: "2026-03-01", employment_status: "left",
                                     left_on: "2026-03-31")
      end
    end

    should "give a leaving date sent before its day, and the day it was sent, to whoever reads the person" do
      upcoming = { left_on: Date.new(2026, 3, 31), upcoming_since: Date.new(2026, 3, 1) }

      assert_equal upcoming, call(person_id: @sam.id)[:upcoming_leaving]
      assert_equal upcoming, call(as: @editor, person_id: @sam.id)[:upcoming_leaving]
    end

    should "give none once the person is forgotten" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .forget_person(@sam.id, effective_on: "2026-03-02", reason: "retention")
      end

      assert_nil call(person_id: @sam.id)[:upcoming_leaving]
    end

    should "give none for someone with no upcoming date" do
      assert_nil call(person_id: @org[:brook].id)[:upcoming_leaving]
    end
  end

  context "held_dates" do
    setup do
      @tenant.update!(org_graph_people_projected_at: Time.current)
      ActsAsTenant.with_tenant(@tenant) do
        @ada = create(:person, tenant: @tenant)
        @cyril = create(:person, tenant: @tenant)
        @admin_self = create(:tenant_user, tenant: @tenant, role: :admin, person: @ada)
        handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        handler.record_person(@ada.id, provider: "espalia", effective_on: "2025-06-01", employment_status: "employed",
                                       started_on: "2025-06-01")
        handler.record_person(@cyril.id, provider: "espalia", effective_on: "2025-06-01", employment_status: "employed",
                                         started_on: "2025-06-01")
        handler.leave(@cyril.id, provider: "espalia", effective_on: "2026-04-30")
        handler.return_to_work(@cyril.id, provider: "espalia", effective_on: "2026-06-01")
      end
    end

    should "give the dates the corrections take back to a caller who may correct them" do
      assert_equal({ returned_on: nil, started_on: Date.new(2025, 6, 1) }, call(person_id: @ada.id)[:held_dates])
      assert_equal({ returned_on: Date.new(2026, 6, 1), started_on: nil }, call(person_id: @cyril.id)[:held_dates])
      assert_equal({ returned_on: Date.new(2026, 6, 1), started_on: nil }, call(as: @editor, person_id: @cyril.id)[:held_dates])
    end

    should "give none to the person themselves, who may not correct their own" do
      assert_equal({ returned_on: nil, started_on: nil }, call(as: @admin_self, person_id: @ada.id)[:held_dates])
    end

    should "give none while the Org Graph does not hold people's status" do
      @tenant.update!(org_graph_people_projected_at: nil)

      assert_equal({ returned_on: nil, started_on: nil }, call(person_id: @cyril.id)[:held_dates])
    end

    should "give none for a forgotten person" do
      ActsAsTenant.with_tenant(@tenant) { @cyril.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }

      assert_equal({ returned_on: nil, started_on: nil }, call(person_id: @cyril.id)[:held_dates])
    end
  end

  should "say when a membership was last checked once it goes stale" do
    travel 91.days
    checkout = call(person_id: @org[:brook].id)[:memberships].first

    assert_equal({ last_checked_on: 91.days.ago.to_date, checked_by: nil }, checkout[:stale])
  end

  should "date a membership's last check on the tenant's day, as the confirmation does" do
    @tenant.update!(time_zone: "Pacific/Auckland")
    day = Date.current + 1
    travel_to(day.to_time(:utc) + 20.hours) do
      ActsAsTenant.with_tenant(@tenant) do
        context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: create(:person, tenant: @tenant))
        Operations::OrgGraph::ConfirmFact.call(context:, params: { person_id: @org[:brook].id, fact: "membership", unit_id: @org[:checkout] })
      end
    end
    travel_to(day.to_time(:utc) + 20.hours + 91.days)

    assert_equal day + 1, call(person_id: @org[:brook].id)[:memberships].first[:stale][:last_checked_on]
  end

  should "read a forgotten person as a former member" do
    ActsAsTenant.with_tenant(@tenant) { @org[:brook].update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current) }

    result = call(person_id: @org[:brook].id)

    assert_equal [ Person::FORMER_MEMBER, true ], result[:person].values_at(:name, :forgotten)
    assert_not_empty result[:history]
    assert_not_includes result.to_json, "Brook Tamsin"
  end

  should "refuse a person id that names no one" do
    assert_raises(Operations::Base::ParameterError) { call(person_id: SecureRandom.uuid_v7) }
  end

  should "read for an Org Graph editor, and refuse a member who holds no grant" do
    assert_equal @org[:brook].id, call(as: @editor, person_id: @org[:brook].id)[:person][:id]

    member = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member) }
    assert_raises(Pundit::NotAuthorizedError) { call(as: member, person_id: @org[:brook].id) }
  end
end
