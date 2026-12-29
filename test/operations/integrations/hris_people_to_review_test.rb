# frozen_string_literal: true

require "test_helper"

class Operations::Integrations::HrisPeopleToReviewTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant, :with_hibob_config, hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                                                  org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    in_tenant do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @member = create(:tenant_user, tenant: @tenant, role: :member)
      %i[dot brook faye].each { @org[it].update_columns(external_id: "bob-#{it}", hris_source: "hibob") }
      @org[:faye].update_columns(status: "inactive")
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .set_fact_provider("employment_status", "hibob", effective_on: Date.current)
    end
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "refuse a member" do
    assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: @member) }
  end

  should "list nobody while the HRIS that supplied them is connected" do
    assert_equal({ count: 0, groups: [] }, call)
  end

  context "once the HRIS is disconnected" do
    setup { @tenant.disconnect_hris! }

    should "list the active people it supplied by id and name, by name, with the facts it still supplies" do
      assert_equal({ count: 2, groups: [ { provider: "hibob", held_facts: %w[employment_status], count: 2,
                                           people: [ person(:brook), person(:dot) ], next_offset: nil } ] }, call)
    end

    should "leave out someone who left, someone added by hand and someone forgotten" do
      in_tenant { @org[:dot].update_columns(forgotten_at: Time.current, name: "Former member", email: nil, external_id: nil) }

      assert_equal [ person(:brook) ], call[:groups].sole[:people]
    end

    should "hold true to the card: a leaving by hand is refused until the fact is handed back to Espalia" do
      error = assert_raises(RuntimeError) { mark_left(:brook) }
      assert_equal "HiBob supplies employment_status; change it there", error.message

      in_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .set_fact_provider("employment_status", "espalia", effective_on: Date.current)
      end
      assert_equal [], call[:groups].sole[:held_facts]

      mark_left(:brook)
      assert_equal [ person(:dot) ], call[:groups].sole[:people]
    end
  end

  should "name the facts HiBob still supplies while a Structure rebuild has emptied their rows" do
    @tenant.disconnect_hris!
    in_tenant { OrgFactProvider.delete_all }

    assert_equal %w[employment_status], call[:groups].sole[:held_facts]
  end

  should "name at most a page of people in each group, from the offset, with the offset for the rest" do
    @tenant.disconnect_hris!
    in_tenant { 99.times { create(:person, tenant: @tenant, name: format("Zed %03d", it), external_id: "bob-z#{it}", hris_source: "hibob") } }

    first = call[:groups].sole
    assert_equal [ 101, 100, 100 ], [ first[:count], first[:people].size, first[:next_offset] ]
    assert_equal [ person(:brook), person(:dot) ], first[:people].first(2)

    last = call(offset: 100)[:groups].sole
    assert_equal [ [ "Zed 098" ], nil ], [ last[:people].pluck(:person_name), last[:next_offset] ]
  end

  should "list someone another HRIS supplied while HiBob is connected" do
    in_tenant { @org[:ezra].update_columns(external_id: "bhr-1", hris_source: "bamboohr") }

    assert_equal({ count: 1, groups: [ { provider: "bamboohr", held_facts: [], count: 1, people: [ person(:ezra) ], next_offset: nil } ] }, call)
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def person(key) = { person_id: @org[key].id, person_name: @org[key].name }

  def mark_left(key)
    in_tenant do
      OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person))
                              .mark_left(@org[key].id, effective_on: Date.current)
    end
  end

  def call(tenant_user: @admin, **params)
    in_tenant do
      Operations::Integrations::HrisPeopleToReview.call(
        context: AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person), params:
      )
    end
  end
end
