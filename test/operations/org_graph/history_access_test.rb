# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::HistoryAccessTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM
  TOOLS = {
    "org_graph_as_of" => [ Operations::OrgGraph::AsOf, { date: "2026-02-15" } ],
    "org_graph_changes_between" => [ Operations::OrgGraph::ChangesBetween, { from: "2026-01-31", to: "2026-02-15" } ]
  }.freeze

  setup do
    @tenant = create(:tenant)
    handler = OrgGraph::CommandHandler.new(actor: SYSTEM)
    structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    squads, @payments, @lending, archive = Array.new(4) { SecureRandom.uuid_v7 }

    travel_to Time.zone.parse("2026-02-01 09:00")
    as_tenant do
      @member, @owners_manager, @manager, @editor, @admin = create_list(:person, 5, tenant: @tenant)
      @owner = create(:person, tenant: @tenant, manager: @owners_manager)
      @former_owners_manager, @retired_units_manager = create_list(:person, 2, tenant: @tenant)
      @retired_units_owner = create(:person, tenant: @tenant, manager: @retired_units_manager)
      @former_owner = create(:person, tenant: @tenant, manager: @former_owners_manager, status: "inactive")
      @ada = create(:person, tenant: @tenant, manager: @manager)
      @skip_level_manager = create(:person, tenant: @tenant)
      create(:person, tenant: @tenant, manager: create(:person, tenant: @tenant, manager: @skip_level_manager, status: "inactive"))
      structure.define_taxonomy([ { level_id: squads, name: "Squad" } ], effective_on: "2026-01-01")
      structure.create_unit(@payments, "Payments", level_id: squads, effective_on: "2026-01-01")
      structure.create_unit(@lending, "Lending", level_id: squads, effective_on: "2026-01-01")
      handler.record_person(@owner.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "employed",
                                       title: "Lead", manager_id: @owners_manager.id)
      structure.add_unit_owner(@payments, @owner.id, effective_on: "2026-02-01")
      handler.record_person(@former_owner.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "employed",
                                              title: "Lead", manager_id: @former_owners_manager.id)
      structure.add_unit_owner(@lending, @former_owner.id, effective_on: "2026-02-01")
      structure.create_unit(archive, "Archive", level_id: squads, effective_on: "2026-01-01")
      handler.record_person(@retired_units_owner.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "employed",
                                                    title: "Lead", manager_id: @retired_units_manager.id)
      structure.add_unit_owner(archive, @retired_units_owner.id, effective_on: "2026-01-01")
      structure.retire_unit(archive, effective_on: "2026-01-15")
      handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "employed",
                                     title: "Engineer", manager_id: @manager.id)
      handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
    end
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: context_for(@admin, role: :admin))
                                       .declare_structure(@payments, levels: [ { level_id: SecureRandom.uuid_v7, name: "Stream" } ],
                                                                     conversion: {}, effective_on: "2026-02-01")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def context_for(person, **grants)
    as_tenant do
      user = create(:user)
      AuthorizationContext.new(user:, tenant_user: create(:tenant_user, user:, tenant: @tenant, person:, **grants), person:)
    end
  end

  def readers
    { "a plain member" => { context: context_for(@member), summary: false, full: false },
      "a member's manager who owns no unit" => { context: context_for(@manager), summary: true, full: false },
      "a skip-level manager whose direct report has left" => { context: context_for(@skip_level_manager), summary: true, full: false },
      "a unit's owner who is no longer active" => { context: context_for(@former_owner), summary: false, full: false },
      "the manager of an owner who is no longer active" => { context: context_for(@former_owners_manager), summary: false, full: false },
      "the owner of a retired unit only" => { context: context_for(@retired_units_owner), summary: false, full: false },
      "the manager of a retired unit's owner, who is still active" => { context: context_for(@retired_units_manager), summary: true, full: false },
      "a unit's owner" => { context: context_for(@owner), summary: true, full: false },
      "the manager of a unit's owner" => { context: context_for(@owners_manager), summary: true, full: false },
      "an Org Graph editor" => { context: context_for(@editor, org_graph_editor: true), summary: true, full: true },
      "an admin" => { context: context_for(@admin, role: :admin), summary: true, full: true } }
  end

  def call(operation, context, **params) = as_tenant { operation.call(context:, params:) }

  def refused(message, operation, context, **params)
    error = assert_raises(Pundit::NotAuthorizedError, message) { call(operation, context, **params) }
    error.message
  end

  should "open summaries to those who may open the Units view, and full mode to admins and editors" do
    readers.each do |reader, access|
      access => { context:, summary:, full: }
      if summary
        assert call(Operations::OrgGraph::Units, context).key?(:units), "Units: #{reader}"
      else
        refused("Units: #{reader}", Operations::OrgGraph::Units, context)
      end

      TOOLS.each do |tool, (operation, params)|
        if summary
          assert_not call(operation, context, **params).key?(tool == "org_graph_as_of" ? :people : :changes), "#{tool}: #{reader}'s summary"
        else
          assert_equal Operations::OrgGraph::HistoryAccess::REFUSAL,
                       refused("#{tool}: #{reader}'s summary", operation, context, **params)
        end

        if full
          assert call(operation, context, **params, mode: "full").key?(tool == "org_graph_as_of" ? :people : :changes), "#{tool}: #{reader}"
        else
          expected = summary ? Operations::OrgGraph::HistoryAccess::FULL_MODE_REFUSAL : Operations::OrgGraph::HistoryAccess::REFUSAL
          assert_equal expected, refused("#{tool}: #{reader}'s full mode", operation, context, **params, mode: "full")
        end
      end
    end
  end

  should "show a skip-level manager a unit's activity, but not the organisation's or a unit's structure" do
    context = context_for(@skip_level_manager)

    assert call(Operations::OrgGraph::Activity, context, unit_id: @payments).key?(:groups)
    refused("organisation activity", Operations::OrgGraph::Activity, context)
    refused("unit structure", Operations::OrgGraph::UnitStructure, context, unit_id: @payments)
  end

  should "refuse a global admin who is no member of the tenant, in either mode" do
    context = AuthorizationContext.new(user: create(:user, global_admin: true), tenant_user: nil, person: nil)

    TOOLS.each do |tool, (operation, params)|
      [ {}, { mode: "full" } ].each do |mode|
        assert_equal Operations::OrgGraph::HistoryAccess::REFUSAL, refused("#{tool} #{mode}", operation, context, **params, **mode)
      end
    end
  end

  should "refuse a plain member the same way whatever the dates or unit" do
    context = context_for(@member)
    asks = { "org_graph_as_of" => [ { date: "1999-01-01" }, { date: "2026-02-15", unit_id: @payments },
                                    { date: "2026-02-15", unit_id: SecureRandom.uuid_v7 } ],
             "org_graph_changes_between" => [ { from: "1999-01-01", to: "1999-01-02" }, { from: "2026-01-31", to: "2026-02-15" } ] }

    asks.each do |tool, params_list|
      operation = TOOLS.fetch(tool).first
      params_list.each do |params|
        assert_equal Operations::OrgGraph::HistoryAccess::REFUSAL, refused("#{tool} #{params}", operation, context, **params)
      end
    end
  end

  should "show those the Units view admits the same units the Units list shows them" do
    [ context_for(@owner), context_for(@owners_manager) ].each do |context|
      listed = call(Operations::OrgGraph::Units, context)[:units].map { it[:id] }

      assert_includes listed, @lending
      assert_equal listed.sort, call(Operations::OrgGraph::AsOf, context, date: Date.current.iso8601)[:units].map { it[:id] }.sort
    end
  end

  should "give an owner's summary no person id, on both tools" do
    person_ids = [ @member, @owner, @owners_manager, @manager, @editor, @admin, @ada, @former_owner, @former_owners_manager,
                   @retired_units_owner, @retired_units_manager ].map(&:id)
    context = context_for(@owner)

    TOOLS.each do |tool, (operation, params)|
      summary = call(operation, context, **params).to_json
      person_ids.each { assert_not_includes summary, it, tool }
    end
    assert_equal [ @payments ], call(Operations::OrgGraph::AsOf, context, date: "2026-02-15")[:structures].map { it[:unit_id] }
  end

  should "give Units-view readers the editor's exact summary counts, with no minimum" do
    travel_to Time.zone.parse("2026-02-10 09:00")
    as_tenant do
      handler = OrgGraph::CommandHandler.new(actor: SYSTEM)
      handler.change_title(@ada.id, "Senior Engineer", **ESPALIA, effective_on: "2026-02-10")
      handler.change_manager(@ada.id, @member.id, **ESPALIA, effective_on: "2026-02-05")
    end
    editor = context_for(@editor, org_graph_editor: true)
    one_day = { from: "2026-02-09", to: "2026-02-10" }
    asks = { Operations::OrgGraph::AsOf => [ { date: "2026-02-15" }, { date: "2026-02-15", unit_id: @payments } ],
             Operations::OrgGraph::ChangesBetween => [ one_day, { **one_day, by: "learned" } ] }

    whole, payments = asks[Operations::OrgGraph::AsOf].map { call(Operations::OrgGraph::AsOf, editor, **it) }
    by_effective, by_learned = asks[Operations::OrgGraph::ChangesBetween].map { call(Operations::OrgGraph::ChangesBetween, editor, **it) }
    assert_equal({ @payments => 1, @lending => 0 }, whole[:units].to_h { [ it[:id], it[:member_count] ] })
    assert_equal({ @payments => 1 }, payments[:units].to_h { [ it[:id], it[:member_count] ] })
    assert_equal [ { fact_changed: 1 }, { "title" => 1 } ], [ by_effective[:counts].reject { |_, count| count.zero? }, by_effective[:fact_counts] ]
    assert_equal [ { fact_changed: 2 }, { "title" => 1, "manager" => 1 } ], [ by_learned[:counts].reject { |_, count| count.zero? }, by_learned[:fact_counts] ]
    [ context_for(@owner), context_for(@owners_manager) ].each do |context|
      asks.each do |operation, params_list|
        params_list.each { assert_equal call(operation, editor, **it), call(operation, context, **it), "#{operation} #{it}" }
      end
    end
  end

  should "keep a unit's owners for full mode" do
    context = context_for(@admin, role: :admin)

    full = call(Operations::OrgGraph::AsOf, context, date: "2026-02-15", mode: "full")
    summary = call(Operations::OrgGraph::AsOf, context, date: "2026-02-15")

    assert_equal [ @owner.id ], full[:units].find { it[:id] == @payments }[:owner_ids]
    assert_not summary[:units].first.key?(:owner_ids)
  end
end
