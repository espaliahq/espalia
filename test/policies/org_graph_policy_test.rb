# frozen_string_literal: true

require "test_helper"

class OrgGraphPolicyTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    department, team, squad = Array.new(3) { SecureRandom.uuid_v7 }
    @engineering_id, @payments_id, @billing_id, @product_id = Array.new(4) { SecureRandom.uuid_v7 }

    as_tenant do
      @handler.define_taxonomy([ { level_id: department, name: "Department" }, { level_id: team, name: "Team" },
                                 { level_id: squad, name: "Squad" } ], effective_on: "2026-01-01")
      @handler.create_unit(@engineering_id, "Engineering", level_id: department, effective_on: "2026-01-01")
      @handler.create_unit(@payments_id, "Payments", level_id: team, parent_id: @engineering_id, effective_on: "2026-01-01")
      @handler.create_unit(@billing_id, "Billing", level_id: squad, parent_id: @payments_id, effective_on: "2026-01-01")
      @handler.create_unit(@product_id, "Product", level_id: department, effective_on: "2026-01-01")
      @lead = create(:person, tenant: @tenant)
      @report = create(:person, tenant: @tenant, manager: @lead)
      @other = create(:person, tenant: @tenant)
    end
  end

  context "with no tenant membership" do
    should "deny everything" do
      policy = policy_for(AuthorizationContext.new(user: create(:user), tenant_user: nil, person: @lead))

      assert_not policy.show?
      assert_not policy.show_units?
      assert_not policy.edit_settings?
      assert_not policy.choose_source?
      assert_not policy.edit_structure?
      assert_not policy.edit_unit?(unit(@engineering_id))
      assert_not policy.edit_membership?(@report, unit(@product_id))
    end
  end

  context "as a tenant member with no grant" do
    should "see the Org Graph and change nothing" do
      policy = policy_for(context_for(@other))

      assert policy.show?
      assert_not policy.show_units?
      assert_not policy.edit_settings?
      assert_not policy.choose_source?
      assert_not policy.edit_taxonomy?
      assert_not policy.edit_structure_of?(unit(@engineering_id))
      assert_not policy.edit_structure?
      assert_not policy.create_unit?(nil)
      assert_not policy.edit_unit?(unit(@engineering_id))
      assert_not policy.edit_membership?(@report, unit(@product_id))
    end
  end

  context "as a tenant admin" do
    should "change anything" do
      policy = policy_for(context_for(@other, role: :admin))

      assert_full_rights policy
      assert policy.show_units?
      assert policy.edit_settings?
      assert policy.choose_source?
      assert policy.edit_taxonomy?
      assert [ nil, unit(@payments_id) ].all? { policy.edit_structure_of?(it) }
    end
  end

  context "as an Org Graph editor" do
    should "change anything without being an admin" do
      policy = policy_for(context_for(@other, org_graph_editor: true))

      assert_full_rights policy
      assert policy.show_units?
      assert policy.edit_settings?, "an editor sees the levels and freshness panels"
      assert_not policy.choose_source?, "choosing an HRIS source is for admins"
      assert policy.edit_taxonomy?
      assert [ nil, unit(@payments_id) ].all? { policy.edit_structure_of?(it) }
    end
  end

  context "marking someone as left or returned" do
    setup do
      as_tenant { create(:tenant_user, tenant: @tenant, user: create(:user, email: @report.email), person: nil, role: :admin) }
    end

    should "let an editor mark someone no admin login reaches, but not someone a person-less admin login reaches" do
      editor = policy_for(context_for(@other, org_graph_editor: true))

      as_tenant do
        assert editor.mark_status?(@lead)
        assert_not editor.mark_status?(@report)
      end
    end

    should "let an admin mark someone a person-less admin login reaches" do
      assert as_tenant { policy_for(context_for(@other, role: :admin)).mark_status?(@report) }
    end

    should "let a member with no grant mark no one" do
      assert_not as_tenant { policy_for(context_for(@other)).mark_status?(@lead) }
    end
  end

  context "as a unit owner" do
    setup do
      as_tenant { @handler.add_unit_owner(@payments_id, @other.id, effective_on: "2026-01-01") }
      @policy = policy_for(context_for(@other))
    end

    should "change the unit and every unit beneath it, their structures included" do
      assert @policy.edit_structure_of?(unit(@payments_id))
      assert @policy.edit_structure_of?(unit(@billing_id))
      assert @policy.edit_unit?(unit(@payments_id))
      assert @policy.edit_unit?(unit(@billing_id))
      assert @policy.create_unit?(unit(@billing_id))
      assert @policy.edit_membership?(@report, unit(@billing_id))
    end

    should "keep the rights over a unit beneath that has owners of its own" do
      as_tenant { @handler.add_unit_owner(@billing_id, @lead.id, effective_on: "2026-02-01") }

      assert @policy.edit_unit?(unit(@billing_id))
    end

    should "not change the unit above, a unit elsewhere, or anything tenant-wide" do
      assert_not @policy.edit_unit?(unit(@engineering_id))
      assert_not @policy.edit_unit?(unit(@product_id))
      assert_not @policy.edit_structure_of?(unit(@engineering_id))
      assert_not @policy.edit_structure_of?(nil)
      assert_not @policy.edit_structure?
      assert_not @policy.create_unit?(nil)
      assert_not @policy.edit_membership?(@report, unit(@product_id))
    end

    should "move a unit only to where they also hold rights" do
      assert @policy.move_unit?(unit(@billing_id), unit(@payments_id))
      assert_not @policy.move_unit?(unit(@billing_id), unit(@product_id))
      assert_not @policy.move_unit?(unit(@billing_id), nil)
    end

    should "record a succession only when they hold every unit it names" do
      assert @policy.record_succession?([ unit(@payments_id), unit(@billing_id) ])
      assert_not @policy.record_succession?([ unit(@billing_id), unit(@product_id) ])
    end

    should "move a member only between units they hold" do
      assert @policy.move_membership?(@other, unit(@payments_id), unit(@billing_id))
      assert_not @policy.move_membership?(@other, unit(@billing_id), unit(@product_id))
    end

    should "see the Units view" do
      assert @policy.show_units?
    end

    should "lose the rights once they leave" do
      as_tenant { @other.update!(status: "inactive") }
      policy = policy_for(context_for(@other))

      assert_not policy.edit_unit?(unit(@billing_id))
      assert_not policy.show_units?
    end
  end

  context "with a retired unit (#790)" do
    setup do
      as_tenant { @handler.retire_unit(@billing_id, effective_on: "2026-02-01") }
    end

    should "let an admin or an editor open it, and no live unit or missing one" do
      [ context_for(@other, role: :admin), context_for(@other, org_graph_editor: true) ].each do |context|
        policy = policy_for(context)

        assert policy.show_retired_unit?(unit(@billing_id))
        assert_not policy.show_retired_unit?(unit(@payments_id))
        assert_not policy.show_retired_unit?(nil)
      end
    end

    should "let anyone the Units view admits open it, as they read it the day before it retired" do
      as_tenant { @handler.add_unit_owner(@product_id, @report.id, effective_on: "2026-01-01") }

      assert policy_for(context_for(@report)).show_retired_unit?(unit(@billing_id))
    end

    should "let a manager open what their report may: an owner's, an editor's or another manager's" do
      as_tenant { @handler.add_unit_owner(@product_id, @report.id, effective_on: "2026-01-01") }
      assert policy_for(context_for(@lead)).show_retired_unit?(unit(@billing_id))

      editor_lead = as_tenant { create(:person, tenant: @tenant) }
      editor = as_tenant { create(:person, tenant: @tenant, manager: editor_lead) }
      assert policy_for(context_for(editor, org_graph_editor: true)).show_retired_unit?(unit(@billing_id))
      assert policy_for(context_for(editor_lead)).show_retired_unit?(unit(@billing_id))

      skip_lead = as_tenant { create(:person, tenant: @tenant).tap { @lead.update!(manager: it) } }
      assert policy_for(context_for(skip_lead)).show_retired_unit?(unit(@billing_id))
    end

    should "refuse a member with no right, and one who has left" do
      assert_not policy_for(context_for(@other)).show_retired_unit?(unit(@billing_id))

      as_tenant { @report.update!(status: "inactive") }
      assert_not policy_for(context_for(@lead)).show_retired_unit?(unit(@billing_id))
    end
  end

  context "with a unit or person the Org Graph doesn't hold" do
    should "leave it to an admin or an editor" do
      owner = policy_for(context_for(@other))
      as_tenant { @handler.add_unit_owner(@engineering_id, @other.id, effective_on: "2026-01-01") }

      assert_not owner.edit_unit?(nil)
      assert_not owner.create_unit?(nil)
      assert_not policy_for(context_for(@lead)).edit_membership?(nil, nil)
      assert policy_for(context_for(@lead, org_graph_editor: true)).edit_membership?(nil, nil)
    end

    should "refuse an owner a person the graph doesn't hold, even in a unit they own" do
      as_tenant { @handler.add_unit_owner(@payments_id, @other.id, effective_on: "2026-01-01") }
      owner = policy_for(context_for(@other))

      assert_not owner.edit_membership?(nil, unit(@payments_id))
      assert_not owner.move_membership?(nil, unit(@payments_id), unit(@billing_id))
    end

    should "still let the manager chain end a membership of a unit that is gone" do
      assert policy_for(context_for(@lead)).edit_membership?(@report, nil)
    end
  end

  context "as a skip-level manager whose direct reports have all left" do
    setup do
      @grandreport = as_tenant do
        @report.update!(status: "inactive")
        create(:person, tenant: @tenant, manager: @report)
      end
      @policy = policy_for(context_for(@lead))
    end

    should "place only the people below them who are active" do
      assert @policy.edit_membership?(@grandreport, unit(@product_id))
      assert @policy.move_membership?(@grandreport, unit(@product_id), unit(@billing_id))
      assert_not @policy.edit_membership?(@report, unit(@product_id))
      assert_not @policy.edit_membership?(@other, unit(@product_id))
    end

    should "hold no structure, owner or unit rights" do
      [ @engineering_id, @payments_id, @billing_id, @product_id ].each do |id|
        assert_not @policy.edit_unit?(unit(id))
        assert_not @policy.create_unit?(unit(id))
        assert_not @policy.edit_structure_of?(unit(id))
      end
      assert_not @policy.edit_structure?
      assert_not @policy.edit_taxonomy?
      assert_not @policy.edit_settings?
      assert_not @policy.record_succession?([ unit(@payments_id) ])
    end
  end

  context "in a person's manager chain" do
    setup { @policy = policy_for(context_for(@lead)) }

    should "place their report in a unit they don't own, and move or end it" do
      assert @policy.edit_membership?(@report, unit(@product_id))
      assert @policy.move_membership?(@report, unit(@product_id), unit(@billing_id))
    end

    should "count a skip-level manager too" do
      grandreport = as_tenant { create(:person, tenant: @tenant, manager: @report) }

      assert @policy.edit_membership?(grandreport, unit(@product_id))
    end

    should "not change anyone else's memberships, or the unit itself" do
      assert_not @policy.edit_membership?(@other, unit(@product_id))
      assert_not @policy.edit_unit?(unit(@product_id))
      assert_not @policy.edit_structure?
    end

    should "see the Units view and open their report, with an active direct report (#632)" do
      assert @policy.manages_someone?
      assert @policy.show_units?
      assert @policy.show_person?(@report)
      assert_not @policy.show_person?(@other)
    end

    should "hold no structure, owner or unit rights for it" do
      [ @engineering_id, @payments_id, @billing_id, @product_id ].each do |id|
        assert_not @policy.edit_unit?(unit(id))
        assert_not @policy.create_unit?(unit(id))
        assert_not @policy.edit_structure_of?(unit(id))
      end
      assert_not @policy.edit_structure?
      assert_not @policy.edit_taxonomy?
      assert_not @policy.edit_settings?
      assert_not @policy.record_succession?([ unit(@payments_id) ])
    end

    should "not count a report who has left" do
      as_tenant { @report.update!(status: "inactive") }

      assert_not policy_for(context_for(@lead)).show_units?
    end

    should "not count a report who was forgotten" do
      as_tenant { @report.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil) }

      assert_not policy_for(context_for(@lead)).show_units?
    end

    should "count someone further down, through a report who has left" do
      grandreport = as_tenant do
        @report.update!(status: "inactive")
        create(:person, tenant: @tenant, manager: @report)
      end
      policy = policy_for(context_for(@lead))

      assert policy.manages_someone?
      assert policy.show_units?
      assert policy.show_person?(grandreport)
    end

    should "not count a chain whose people have all left or were forgotten" do
      as_tenant do
        @report.update!(status: "inactive")
        create(:person, tenant: @tenant, manager: @report, status: "inactive")
        create(:person, tenant: @tenant, manager: @report)
          .update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
      end

      assert_not policy_for(context_for(@lead)).manages_someone?
      assert_not policy_for(context_for(@lead)).show_units?
    end

    should "not open a report who has left or was forgotten, while another report keeps the view" do
      left, forgotten = as_tenant do
        [ create(:person, tenant: @tenant, manager: @lead, status: "inactive"),
          create(:person, tenant: @tenant, manager: @lead).tap do
            it.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
          end ]
      end
      policy = policy_for(context_for(@lead))

      assert policy.show_units?
      assert_not policy.show_person?(left)
      assert_not policy.show_person?(forgotten)
    end

    should "reach an active grandreport through a manager who has left, as placing them does" do
      grandreport = as_tenant do
        middle = create(:person, tenant: @tenant, manager: @lead, status: "inactive")
        create(:person, tenant: @tenant, manager: middle)
      end
      policy = policy_for(context_for(@lead))

      assert policy.show_person?(grandreport)
      assert policy.edit_membership?(grandreport, unit(@product_id))
    end

    should "decide each person as the walk it replaced did" do
      everyone = as_tenant do
        left = create(:person, tenant: @tenant, manager: @lead, status: "inactive")
        gone = create(:person, tenant: @tenant, manager: @lead)
        below = [ create(:person, tenant: @tenant, manager: left),
                  create(:person, tenant: @tenant, manager: left, status: "inactive"),
                  create(:person, tenant: @tenant, manager: gone) ]
        gone.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
        [ @report, @other, left, gone, *below ]
      end
      before = as_tenant { @lead.all_reports.active.remembered.pluck(:id).to_set }
      policy = policy_for(context_for(@lead))

      everyone.each { |person| assert_equal before.include?(person.id), policy.show_person?(person), person.id }
    end

    should "not admit someone who manages nobody" do
      assert_not policy_for(context_for(@other)).manages_someone?
      assert_not policy_for(context_for(@other)).show_units?
    end

    should "lose the view once they leave, with reports only further down" do
      as_tenant do
        create(:person, tenant: @tenant, manager: @report)
        @report.update!(status: "inactive")
        @lead.update!(status: "inactive")
      end

      assert_not policy_for(context_for(@lead)).manages_someone?
      assert_not policy_for(context_for(@lead)).show_units?
    end

    should "lose the rights once they leave" do
      as_tenant { @lead.update!(status: "inactive") }
      policy = policy_for(context_for(@lead))

      assert_not policy.edit_membership?(@report, unit(@product_id))
      assert_not policy.show_units?
      assert_not policy.show_person?(@report)
    end
  end

  private

  def as_tenant(&block)
    ActsAsTenant.with_tenant(@tenant, &block)
  end

  def unit(id)
    as_tenant { OrgUnit.find(id) }
  end

  def context_for(person, role: :member, org_graph_editor: false)
    user = create(:user)
    tenant_user = as_tenant do
      create(:tenant_user, tenant: @tenant, user:, person:, role:, org_graph_editor:)
    end
    AuthorizationContext.new(user:, tenant_user:, person:)
  end

  def policy_for(context)
    OrgGraphPolicy.new(context, :org_graph)
  end

  def assert_full_rights(policy)
    assert policy.edit_structure?
    assert policy.create_unit?(nil)
    assert policy.edit_unit?(unit(@billing_id))
    assert policy.move_unit?(unit(@billing_id), nil)
    assert policy.record_succession?([ unit(@product_id), unit(@billing_id) ])
    assert policy.edit_membership?(@other, unit(@product_id))
    assert policy.move_membership?(@other, unit(@product_id), unit(@billing_id))
  end
end
