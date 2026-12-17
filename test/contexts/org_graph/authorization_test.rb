# frozen_string_literal: true

require "test_helper"

class OrgGraph::AuthorizationTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @department, @team = Array.new(2) { SecureRandom.uuid_v7 }
    @engineering_id, @payments_id, @product_id = Array.new(3) { SecureRandom.uuid_v7 }

    system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    system.define_taxonomy([ { level_id: @department, name: "Department" }, { level_id: @team, name: "Team" } ],
      effective_on: "2026-01-01")
    system.create_unit(@engineering_id, "Engineering", level_id: @department, effective_on: "2026-01-01")
    system.create_unit(@payments_id, "Payments", level_id: @team, parent_id: @engineering_id, effective_on: "2026-01-01")
    system.create_unit(@product_id, "Product", level_id: @department, effective_on: "2026-01-01")

    @lead = create(:person, tenant: @tenant, name: "Lead")
    @report = create(:person, tenant: @tenant, name: "Report", manager: @lead)
    @other = create(:person, tenant: @tenant, name: "Other")
    [ @lead, @report, @other ].each do |person|
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).record_person(person.id, **ESPALIA, employment_status: "employed")
    end
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  context "with no actor" do
    should "refuse to build a handler, so a path that forgets one can't skip the check" do
      [ OrgGraph::CommandHandler, OrgGraph::StructureCommandHandler ].each do |handler|
        assert_raises(ArgumentError) { handler.new }
        error = assert_raises(ArgumentError) { handler.new(actor: nil) }
        assert_match "needs an actor", error.message
        assert_raises(ArgumentError) { handler.new(actor: @lead) }
      end
    end
  end

  context "as the system" do
    should "not be checked" do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

      structure.rename_unit(@product_id, "Products", effective_on: "2026-02-01")
      people.change_title(@other.id, "Engineer", **ESPALIA)
      people.set_membership(@other.id, @product_id, **ESPALIA)

      assert_equal "Products", OrgUnit.find(@product_id).name
      assert OrgMembership.exists?(person_id: @other.id, unit_id: @product_id)
    end
  end

  context "as a member with no grant" do
    setup { @actor = context_for(@other) }

    should "be refused the structure and people's facts, saying who may change them" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(@actor).set_fact_provider("title", "espalia", effective_on: "2026-02-01")
      end

      assert_kind_of Pundit::NotAuthorizedError, error
      assert_equal "Only a tenant admin can choose where a fact or a level comes from", error.message
      assert_raises(OrgGraph::Authorization::Refused) do
        structure(@actor).set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "root.id" }, effective_on: "2026-02-01")
      end
      error = assert_raises(OrgGraph::Authorization::Refused) { structure(@actor).create_unit(SecureRandom.uuid_v7, "Design", level_id: @department, effective_on: "2026-02-01") }
      assert_match "Only a tenant admin or an Org Graph editor", error.message
      assert_raises(OrgGraph::Authorization::Refused) { people(@actor).change_title(@report.id, "Lead", **ESPALIA) }
      assert_raises(OrgGraph::Authorization::Refused) { people(@actor).record_absence(@report.id, **ESPALIA) }
    end

    should "be refused a unit, naming it" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(@actor).rename_unit(@payments_id, "Pay", effective_on: "2026-02-01")
      end

      assert_match "an owner of Payments or a unit above it", error.message
      assert_equal "Payments", OrgUnit.find(@payments_id).name
    end

    should "be refused confirming a person's fact" do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).change_title(@report.id, "Engineer", **ESPALIA)

      assert_raises(OrgGraph::Authorization::Refused) do
        people(@actor).confirm_fact(@report.id, "title", effective_on: "2026-02-02")
      end
    end

    should "be refused someone else's membership" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        people(@actor).set_membership(@report.id, @product_id, **ESPALIA)
      end

      assert_match "that person's manager chain", error.message
      assert_not_includes error.message, @report.name
      assert_not OrgMembership.exists?(person_id: @report.id)
    end

    should "be refused an id that matches no one in the same words" do
      messages = [ @report.id, SecureRandom.uuid ].map do |person_id|
        assert_raises(OrgGraph::Authorization::Refused) { people(@actor).set_membership(person_id, @product_id, **ESPALIA) }.message
      end

      assert_equal 1, messages.uniq.size
    end
  end

  [ [ "a tenant admin", { role: :admin } ], [ "an Org Graph editor", { org_graph_editor: true } ] ].each do |label, grant|
    context "as #{label}" do
      setup { @actor = context_for(@other, **grant) }

      should "change anything Espalia holds" do
        structure(@actor).create_unit(SecureRandom.uuid_v7, "Design", level_id: @department, effective_on: "2026-02-01")
        structure(@actor).move_unit(@payments_id, @product_id, effective_on: "2026-02-01")
        people(@actor).change_title(@report.id, "Lead", **ESPALIA)
        people(@actor).set_membership(@report.id, @product_id, **ESPALIA)

        assert_equal @product_id, OrgUnit.find(@payments_id).parent_id
        assert OrgMembership.exists?(person_id: @report.id, unit_id: @product_id)
      end
    end
  end

  context "choosing where a fact comes from" do
    should "be left to a tenant admin" do
      admin = context_for(@other, role: :admin)
      structure(admin).set_fact_provider("title", "espalia", effective_on: "2026-02-01")
      structure(admin).set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "root.id" }, effective_on: "2026-02-01")

      assert_equal({ "cost_centre" => "root.id" }, OrgFactProvider.fields_for("hibob"))
    end

    should "be refused an Org Graph editor" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(context_for(@other, org_graph_editor: true)).set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "root.id" },
                                                                                                          effective_on: "2026-02-01")
      end

      assert_equal "Only a tenant admin can choose where a fact or a level comes from", error.message
      assert_empty OrgFactProvider.fields_for("hibob")
    end

    should "refuse an Org Graph editor a level handed over, handed back, or added with a provider, and facts claimed" do
      editor = structure(context_for(@other, org_graph_editor: true))
      region = SecureRandom.uuid_v7
      levels = [ { level_id: region, name: "Region", provider: "hibob" }, { level_id: @department, name: "Department" },
                 { level_id: @team, name: "Team" } ]

      refusals = [
        -> { editor.hand_over_level(@team, "hibob", field: "work.team", matches: {}, effective_on: "2026-02-01") },
        -> { editor.hand_back_level(@team, effective_on: "2026-02-01") },
        -> { editor.define_taxonomy(levels, effective_on: "2026-02-01") },
        -> { editor.claim_facts([ "title" ], "hibob", effective_on: "2026-02-01") }
      ].map { assert_raises(OrgGraph::Authorization::Refused, &it).message }

      assert_equal [ "Only a tenant admin can choose where a fact or a level comes from" ], refusals.uniq
      assert_equal %w[Department Team], OrgTaxonomyLevel.top_structure.pluck(:name)
      assert_nil OrgFactProvider.find_by(fact: "title")

      structure(context_for(@other, role: :admin)).define_taxonomy(levels, effective_on: "2026-02-01")
      assert_equal "hibob", OrgTaxonomyLevel.find(region).provider
    end

    should "refuse an Org Graph editor a new level that names an HRIS however its provider is keyed" do
      editor = structure(context_for(@other, org_graph_editor: true))
      region = SecureRandom.uuid_v7
      existing = [ { level_id: @department, name: "Department" }, { level_id: @team, name: "Team" } ]

      [ { "level_id" => region, "name" => "Region", "provider" => "hibob" },
        { level_id: region, name: "Region", provider: "hibob" },
        { level_id: region, name: "Region", provider: :hibob } ].each do |level|
        error = assert_raises(OrgGraph::Authorization::Refused, level.inspect) { editor.define_taxonomy([ level, *existing ], effective_on: "2026-02-01") }

        assert_equal "Only a tenant admin can choose where a fact or a level comes from", error.message
      end

      [ "HiBob", " hibob " ].each do |spelling|
        error = assert_raises(ArgumentError, spelling) do
          editor.define_taxonomy([ { level_id: region, name: "Region", provider: spelling }, *existing ], effective_on: "2026-02-01")
        end

        assert_equal "Unknown provider: #{spelling}", error.message
      end
      assert_equal %w[Department Team], OrgTaxonomyLevel.top_structure.pluck(:name)
    end

    should "let an Org Graph editor add a level with no provider or Espalia's, and restate an HRIS level's own" do
      editor = structure(context_for(@other, org_graph_editor: true))
      region, chapter, guild, pod = Array.new(4) { SecureRandom.uuid_v7 }
      levels = [ { level_id: @department, name: "Department" }, { level_id: @team, name: "Team" } ]

      [ { level_id: chapter, name: "Chapter" }, { "level_id" => guild, "name" => "Guild", "provider" => "espalia" },
        { level_id: pod, name: "Pod", provider: :espalia } ].each do |level|
        editor.define_taxonomy(levels += [ level ], effective_on: "2026-02-01")
      end

      assert_equal %w[espalia], OrgTaxonomyLevel.where(id: [ chapter, guild, pod ]).distinct.pluck(:provider)

      structure(context_for(@other, role: :admin)).define_taxonomy([ { level_id: region, name: "Region", provider: "hibob" }, *levels ],
                                                                    effective_on: "2026-02-01")
      editor.define_taxonomy([ { level_id: region, name: "Region", provider: "hibob" }, *levels.take(1), { level_id: @team, name: "Squad" },
                               *levels.drop(2) ], effective_on: "2026-02-01")

      assert_equal %w[Region Department Squad Chapter Guild Pod], OrgTaxonomyLevel.top_structure.pluck(:name)
      assert_equal "hibob", OrgTaxonomyLevel.find(region).provider
    end
  end

  context "the taxonomy" do
    setup { @levels = [ { level_id: @team, name: "Team" }, { level_id: @department, name: "Department" } ] }

    should "be left to a tenant admin or an Org Graph editor" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(context_for(@other)).define_taxonomy(@levels.reverse, effective_on: "2026-02-01")
      end

      assert_equal "Only a tenant admin or an Org Graph editor can change the organisation's structure", error.message
      assert_equal %w[Department Team], OrgTaxonomyLevel.top_structure.pluck(:name)

      structure(context_for(@other, org_graph_editor: true)).define_taxonomy(@levels.reverse + [ { level_id: SecureRandom.uuid_v7, name: "Squad" } ],
                                                                             effective_on: "2026-02-01")
      assert_equal %w[Department Team Squad], OrgTaxonomyLevel.top_structure.pluck(:name)
    end

    should "leave removing a level to a tenant admin or an Org Graph editor" do
      squad = SecureRandom.uuid_v7
      structure(context_for(@lead, role: :admin)).add_level(squad, "Squad", effective_on: "2026-02-01")

      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(context_for(@other)).remove_level(squad, effective_on: "2026-02-01")
      end

      assert_equal "Only a tenant admin or an Org Graph editor can change the organisation's structure", error.message
      structure(context_for(@other, org_graph_editor: true)).remove_level(squad, effective_on: "2026-02-01")
      assert_equal %w[Department Team], OrgTaxonomyLevel.top_structure.pluck(:name)
    end
  end

  context "a unit's own structure" do
    setup do
      @group = SecureRandom.uuid_v7
      @declaration = { levels: [ { level_id: @group, name: "Group" } ], conversion: { @team => @group }, effective_on: "2026-02-01" }
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).add_unit_owner(@engineering_id, @other.id, effective_on: "2026-01-01")
    end

    should "be left to its owners, anyone above them in the reporting line, an Org Graph editor or a tenant admin" do
      refusal = "You can change Engineering's structure if you own Engineering or a unit above it, " \
                "have such an owner below you in your reporting line, or are an Org Graph editor"
      error = assert_raises(OrgGraph::Authorization::Refused) { structure(context_for(@report)).declare_structure(@engineering_id, **@declaration) }
      assert_equal refusal, error.message

      structure(context_for(@other)).declare_structure(@engineering_id, **@declaration)
      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(context_for(@report)).add_level(SecureRandom.uuid_v7, "Lane", structure_unit_id: @engineering_id, effective_on: "2026-02-01")
      end
      assert_equal refusal, error.message
      structure(context_for(@lead, org_graph_editor: true)).add_level(SecureRandom.uuid_v7, "Lane", structure_unit_id: @engineering_id,
                                                                                                    effective_on: "2026-02-01")

      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(context_for(@report)).withdraw_structure(@engineering_id, conversion: { @group => @team }, effective_on: "2026-02-01")
      end
      assert_equal refusal, error.message
      structure(context_for(@other)).withdraw_structure(@engineering_id, conversion: { @group => @team }, effective_on: "2026-02-01")
      assert_equal @team, OrgUnit.find(@payments_id).level_id
    end

    should "refuse the system a unit's type inside it, writing nothing" do
      structure(context_for(@other)).declare_structure(@engineering_id, **@declaration)
      lane = SecureRandom.uuid_v7
      structure(context_for(@other)).add_level(lane, "Lane", structure_unit_id: @engineering_id, effective_on: "2026-02-01")
      system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

      error = assert_no_difference -> { Rails.configuration.event_store.read.count } do
        assert_raises(OrgGraph::Authorization::Refused) { system.change_unit_kind(@payments_id, lane, effective_on: "2026-02-02") }
      end
      assert_equal "The system cannot change a structure", error.message
      assert_equal @group, OrgUnit.find(@payments_id).level_id
    end

    should "leave the system a unit's type in the organisation's structure" do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).change_unit_kind(@product_id, @team, effective_on: "2026-02-01")

      assert_equal @team, OrgUnit.find(@product_id).level_id
    end

    should "be left to the organisation's admins and editors when the unit is the organisation's own" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        structure(context_for(@other)).add_level(SecureRandom.uuid_v7, "Lane", effective_on: "2026-02-01")
      end
      assert_equal "Only a tenant admin or an Org Graph editor can change the organisation's structure", error.message
    end
  end

  context "as an owner of a unit above" do
    setup do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).add_unit_owner(@engineering_id, @other.id, effective_on: "2026-01-01")
      @actor = context_for(@other)
    end

    should "change the units beneath it and their memberships" do
      squad_id = SecureRandom.uuid_v7
      structure(@actor).create_unit(squad_id, "Checkout", level_id: @team, parent_id: @engineering_id,
        effective_on: "2026-02-01")
      structure(@actor).rename_unit(@payments_id, "Pay", effective_on: "2026-02-01")
      structure(@actor).add_unit_owner(@payments_id, @lead.id, effective_on: "2026-02-01")
      people(@actor).set_membership(@report.id, @payments_id, **ESPALIA)
      people(@actor).move_membership(@report.id, @payments_id, squad_id, effective_on: "2026-02-02")

      assert_equal "Pay", OrgUnit.find(@payments_id).name
      assert OrgMembership.exists?(person_id: @report.id, unit_id: squad_id)
    end

    should "be refused the root, a unit elsewhere, and a move or succession that reaches one" do
      system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      system.add_unit_owner(@product_id, @lead.id, effective_on: "2026-01-01")
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_membership(@lead.id, @product_id, **ESPALIA)

      refusals = {
        "a unit at the root" => -> {
          structure(@actor).create_unit(SecureRandom.uuid_v7, "Design", level_id: @department, effective_on: "2026-02-01")
        },
        "rename Product" => -> { structure(@actor).rename_unit(@product_id, "P", effective_on: "2026-02-01") },
        "move beneath Product" => -> { structure(@actor).move_unit(@payments_id, @product_id, effective_on: "2026-02-01") },
        "succession naming Product" => -> {
          structure(@actor).record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments_id ],
            successor_ids: [ @product_id ], effective_on: "2026-02-01")
        },
        "retire Product" => -> { structure(@actor).retire_unit(@product_id, effective_on: "2026-02-01") },
        "own Product" => -> { structure(@actor).add_unit_owner(@product_id, @other.id, effective_on: "2026-02-01") },
        "membership of Product" => -> { people(@actor).set_membership(@report.id, @product_id, **ESPALIA) },
        "end a membership of Product" => -> {
          people(@actor).end_membership(@lead.id, @product_id, **ESPALIA)
        },
        "move a membership out of Product" => -> {
          people(@actor).move_membership(@lead.id, @product_id, @payments_id, effective_on: "2026-02-02")
        },
        "a person's facts" => -> { people(@actor).change_title(@report.id, "Lead", **ESPALIA) }
      }

      refusals.each do |label, command|
        assert_raises(OrgGraph::Authorization::Refused, label) { command.call }
      end
      assert_equal [ @lead.id ], OrgUnitOwner.where(unit_id: @product_id).pluck(:person_id)
      assert OrgMembership.exists?(person_id: @lead.id, unit_id: @product_id)
    end

    should "record a succession between units they hold, and remove an owner beneath" do
      squad_id = SecureRandom.uuid_v7
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).create_unit(squad_id, "Checkout", level_id: @team,
        parent_id: @engineering_id, effective_on: "2026-01-01")
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).add_unit_owner(@payments_id, @lead.id, effective_on: "2026-01-01")

      structure(@actor).record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments_id ],
        successor_ids: [ squad_id ], effective_on: "2026-02-01")
      structure(@actor).remove_unit_owner(@payments_id, @lead.id, effective_on: "2026-02-01")

      assert_not OrgUnitOwner.exists?(unit_id: @payments_id)
    end

    should "name themselves as the person who made the change" do
      structure(@actor).rename_unit(@payments_id, "Pay", effective_on: "2026-02-01")
      people(@actor).set_membership(@report.id, @payments_id, **ESPALIA)

      renamed = event_store.read.of_type(OrgGraph::Events::UnitRenamed).last
      placed = event_store.read.of_type(OrgGraph::Events::MembershipSet).last
      assert_equal @other.id, renamed.data[:renamed_by_id]
      assert_equal @other.id, placed.data[:set_by_id]
    end

    should "let the system move the members out when they retire a unit" do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_membership(@lead.id, @payments_id, **ESPALIA)

      structure(@actor).retire_unit(@payments_id, effective_on: "2026-03-01")

      assert_not OrgMembership.exists?(person_id: @lead.id, unit_id: @payments_id)
    end

    should "lose the rights once they leave" do
      @other.update!(status: "inactive")

      assert_raises(OrgGraph::Authorization::Refused) do
        structure(context_for(@other)).rename_unit(@payments_id, "Pay", effective_on: "2026-02-01")
      end
    end
  end

  context "in a person's manager chain" do
    setup { @actor = context_for(@lead) }

    should "set, move and end their report's memberships in units they don't own" do
      people(@actor).set_membership(@report.id, @product_id, **ESPALIA)
      people(@actor).move_membership(@report.id, @product_id, @payments_id, effective_on: "2026-02-02")
      people(@actor).end_membership(@report.id, @payments_id, provider: "espalia", effective_on: "2026-02-03")

      assert_not OrgMembership.exists?(person_id: @report.id)
    end

    should "confirm their report's membership, as the person who confirmed it" do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_membership(@report.id, @product_id, **ESPALIA)

      people(@actor).confirm_fact(@report.id, "membership", unit_id: @product_id, effective_on: "2026-02-02")

      confirmed = Rails.configuration.event_store.read.of_type(OrgGraph::Events::FactConfirmed).last
      assert_equal @lead.id, confirmed.data[:confirmed_by_id]
      assert_raises(OrgGraph::Authorization::Refused) do
        people(@actor).confirm_fact(@other.id, "membership", unit_id: @product_id, effective_on: "2026-02-02")
      end
    end

    should "be refused a move between units they don't hold for someone outside their chain" do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).add_unit_owner(@product_id, @lead.id, effective_on: "2026-01-01")
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_membership(@other.id, @product_id, **ESPALIA)

      error = assert_raises(OrgGraph::Authorization::Refused) do
        people(@actor).move_membership(@other.id, @product_id, @payments_id, effective_on: "2026-02-02")
      end
      assert_match "rights over both Product and Payments", error.message
      people(@actor).end_membership(@other.id, @product_id, **ESPALIA)
    end

    should "name someone the Units view lists, and word a leaver and an unknown id alike" do
      leaver = create(:person, tenant: @tenant, name: "Leaver", status: "inactive")
      words = ->(person_id) do
        [ assert_raises(OrgGraph::Authorization::Refused) { people(@actor).set_membership(person_id, @payments_id, **ESPALIA) },
          assert_raises(OrgGraph::Authorization::Refused) do
            people(@actor).move_membership(person_id, @product_id, @payments_id, effective_on: "2026-02-02")
          end ].map(&:message)
      end

      assert words.(@other.id).all? { it.include?("Other's manager chain") }
      assert_equal words.(SecureRandom.uuid), words.(leaver.id)
      assert words.(leaver.id).all? { it.include?("that person's manager chain") }
    end

    should "be refused anyone else's membership and the units themselves" do
      assert_raises(OrgGraph::Authorization::Refused) { people(@actor).set_membership(@other.id, @product_id, **ESPALIA) }
      assert_raises(OrgGraph::Authorization::Refused) do
        structure(@actor).rename_unit(@product_id, "P", effective_on: "2026-02-01")
      end
    end
  end

  private

  def event_store = Rails.configuration.event_store

  def structure(actor) = OrgGraph::StructureCommandHandler.new(actor:)

  def people(actor) = OrgGraph::CommandHandler.new(actor:)

  def context_for(person, role: :member, org_graph_editor: false)
    user = create(:user)
    tenant_user = create(:tenant_user, tenant: @tenant, user:, person:, role:, org_graph_editor:)
    AuthorizationContext.new(user:, tenant_user:, person:)
  end

  context ".structure_refusal" do
    should "write the possessive of a unit's name the way it is spoken" do
      payments, product = [ @payments_id, @product_id ].map { OrgUnit.find(it) }

      assert_match "You can change Payments' structure if you own Payments", OrgGraph::Authorization.structure_refusal(payments)
      assert_match "You can change Product's structure if you own Product", OrgGraph::Authorization.structure_refusal(product)
    end
  end
end
