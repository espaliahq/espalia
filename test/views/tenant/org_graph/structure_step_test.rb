# frozen_string_literal: true

require "test_helper"

class Views::Tenant::OrgGraph::StructureStepTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @user = create(:user)
    @member = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: @user, role: :member, person: @org[:ezra]) }
  end

  def render_step(step, key, tenant_user: @member, **options)
    ActsAsTenant.with_tenant(@tenant) do
      context = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)
      unit = OrgUnit.find(@org[key])
      overview = OrgGraph::UnitsOverview.new(selected_unit_id: unit.id)
      rights = OrgGraphPolicy::UnitRights.new(OrgGraphPolicy.new(context, :org_graph), unit, overview)
      controller = ApplicationController.new
      controller.request = ActionDispatch::TestRequest.create
      options = options.transform_values { it.respond_to?(:call) ? it.call : it }
      html = controller.view_context.render(step.new(unit:, overview:, rights:, effective_on: "2026-11-28", **options))
      Nokogiri::HTML5(html)
    end
  end

  should "refuse a caller without the right in the command's words, naming only the unit" do
    page = render_step(Views::Tenant::OrgGraph::DeclareStructureStep, :checkout)

    assert_equal "You can change Checkout's structure if you own Checkout or a unit above it, " \
                 "have such an owner below you in your reporting line, or are an Org Graph editor.",
                 page.at_css("#org-unit-step-blocked").text.strip
    assert_nil page.at_css("form")
  end

  should "block a move across a withdrawal for a caller who can't change the structure above it (#983)" do
    admin = ActsAsTenant.with_tenant(@tenant) do
      group = SecureRandom.uuid_v7
      admin = create(:tenant_user, tenant: @tenant, user: create(:user), role: :admin)
      OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil))
                                       .declare_structure(@org[:checkout], levels: [ { level_id: group, name: "Group", parent_level_ids: [], top: true } ],
                                                                           conversion: { @org[:squad] => group }, effective_on: "2026-11-01")
      admin
    end
    withdrawn = OrgGraph::StructureAggregate::WithdrawnRules.new(rules: nil, changeable_kind_ids: [], fitting_kind_ids: [])

    page = render_step(Views::Tenant::OrgGraph::StructureMoveStep, :platform, tenant_user: admin, to_top: false,
                                                                              parent: -> { OrgUnit.find(@org[:checkout]) },
                                                                              withdrawn:, withdrawn_editable: false)

    assert_equal "From that date the move also changes the organisation's structure on the days Checkout's structure " \
                 "stood withdrawn, and you can't change it. Choose a later date.",
                 page.at_css("#org-unit-step-blocked").text.strip
    assert_nil page.at_css("form")
  end
end
