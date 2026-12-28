# frozen_string_literal: true

require "test_helper"

# Creating a unit from the Units view and the unit drawer ([#1015](https://github.com/espaliahq/espalia/issues/1015)).
class Tenant::OrgUnitCreationsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @admin_user = create(:user)
    @member_user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member, person: @org[:ada])
      system.add_unit_owner(@org[:payments], @org[:ada].id, effective_on: Date.current)
    end
    sign_in @admin_user
  end

  should "offer a new unit at the top on the Units view, and one beneath a unit in its drawer" do
    get tenant_org_graph_path
    assert page.at_css("a[href='#{new_tenant_org_unit_creation_path}']")

    get edit_tenant_org_unit_path(@org[:platform])
    link = drawer.at_css("section[aria-labelledby='org-unit-sub-units'] a")
    assert_equal "Add a unit beneath", link.text.strip
    assert_equal "Add a unit beneath Platform", link["aria-label"]
    assert_includes link["href"], "parent_id=#{@org[:platform]}"
  end

  should "create a unit beneath a parent, then open its drawer" do
    get new_tenant_org_unit_creation_path(parent_id: @org[:platform])
    assert_equal "Add a unit beneath Platform", drawer.at_css("h2").text.strip
    assert_includes drawer.css("#org-unit-creation-type option").map(&:text), "Squad"

    post tenant_org_unit_creation_path, params: { parent_id: @org[:platform], name: " Ledger ", level_id: @org[:squad] }

    ledger = as_tenant { OrgUnit.live.find_by!(name: "Ledger") }
    assert_redirected_to edit_tenant_org_unit_path(ledger)
    assert_equal "Created Ledger.", flash[:notice]
    assert_equal [ @org[:platform], @org[:squad] ], [ ledger.parent_id, ledger.level_id ]
  end

  should "create a unit at the top" do
    get new_tenant_org_unit_creation_path
    assert_equal "New unit", drawer.at_css("h2").text.strip

    post tenant_org_unit_creation_path, params: { name: "Labs", level_id: @org[:team] }

    assert_nil as_tenant { OrgUnit.live.find_by!(name: "Labs") }.parent_id
  end

  should "come back to the step with the refusal and what was sent" do
    post tenant_org_unit_creation_path, params: { parent_id: @org[:platform], name: "", level_id: @org[:squad], effective_on: "2026-12-01" }

    assert_redirected_to new_tenant_org_unit_creation_path(parent_id: @org[:platform], on: "2026-12-01", level_id: @org[:squad])
    assert_equal "Name can't be blank", flash[:drawer_alert]
  end

  context "for an owner of one unit" do
    setup { sign_in @member_user }

    should "offer no unit at the top, and refuse one there" do
      get tenant_org_graph_path(unit: @org[:payments])
      assert_nil page.at_css("a[href='#{new_tenant_org_unit_creation_path}']")

      get new_tenant_org_unit_creation_path
      assert_equal "You are not authorized to perform this action.", flash[:alert]
    end

    should "create beneath the unit they own" do
      as_tenant { system.set_kind_parents(@org[:squad], parent_ids: [ @org[:team], @org[:squad] ], top: false, effective_on: Date.current) }
      get edit_tenant_org_unit_path(@org[:payments])
      assert drawer.at_css("section[aria-labelledby='org-unit-sub-units'] a")

      post tenant_org_unit_creation_path, params: { parent_id: @org[:payments], name: "Till", level_id: @org[:squad] }

      assert_equal "Created Till.", flash[:notice], flash[:drawer_alert]
      assert_equal @org[:payments], as_tenant { OrgUnit.live.find_by!(name: "Till") }.parent_id
    end

    should "refuse a parent they may not create beneath as one that doesn't exist, on the step and the write" do
      answers = [ @org[:checkout], SecureRandom.uuid_v7 ].map do |parent_id|
        get new_tenant_org_unit_creation_path(parent_id:)
        get_answer = [ response.status, flash[:alert] ]
        post tenant_org_unit_creation_path, params: { parent_id:, name: "Till", level_id: @org[:squad] }
        [ get_answer, [ response.status, flash[:alert] ] ]
      end

      assert_equal answers.first, answers.last
      assert_equal [ 302, "You are not authorized to perform this action." ], answers.first.first
      assert_nil as_tenant { OrgUnit.find_by(name: "Till") }
    end
  end

  context "across a withdrawal of the parent's structure, declared again since" do
    setup do
      @group = SecureRandom.uuid_v7
      as_tenant do
        admin = OrgGraph::StructureCommandHandler.new(actor: admin_context)
        admin.declare_structure(@org[:platform], levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                                  conversion: {}, effective_on: Date.current - 6)
        admin.withdraw_structure(@org[:platform], conversion: {}, effective_on: Date.current - 4)
        admin.declare_structure(@org[:platform], levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                                  conversion: {}, effective_on: Date.current - 2)
      end
      @on = (Date.current - 5).iso8601
    end

    should "ask for the type on the withdrawn days, and ask again when a changed date leaves it out" do
      get new_tenant_org_unit_creation_path(parent_id: @org[:platform], on: @on)
      assert_includes drawer.at_css("#org-unit-creation-withdrawn").text, "Platform's structure stood withdrawn"
      assert_equal [ "Group" ], drawer.css("#org-unit-creation-type option").map(&:text)
      assert_includes drawer.css("#org-unit-creation-withdrawn-type option").map(&:text), "Squad"

      post tenant_org_unit_creation_path, params: { parent_id: @org[:platform], name: "Fold", level_id: @group, effective_on: @on }
      assert_includes flash[:drawer_alert], "Choose the unit's type on those days"
      assert_nil as_tenant { OrgUnit.find_by(name: "Fold") }

      post tenant_org_unit_creation_path, params: { parent_id: @org[:platform], name: "Fold", level_id: @group,
                                                    withdrawn_level_id: @org[:squad], effective_on: @on }
      assert_equal "Created Fold.", flash[:notice], flash[:drawer_alert]
    end
  end

  private

  def admin_context
    tenant_user = TenantUser.find_by!(user: @admin_user)
    AuthorizationContext.new(user: @admin_user, tenant_user:, person: nil)
  end

  def system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def page = Nokogiri::HTML5(response.body)

  def drawer = page.at_css("aside#org-graph-drawer")
end
