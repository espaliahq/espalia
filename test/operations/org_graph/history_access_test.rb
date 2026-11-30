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
    squads, @payments = SecureRandom.uuid_v7, SecureRandom.uuid_v7

    travel_to Time.zone.parse("2026-02-01 09:00")
    as_tenant do
      @member, @owners_manager, @manager, @editor, @admin = create_list(:person, 5, tenant: @tenant)
      @owner = create(:person, tenant: @tenant, manager: @owners_manager)
      @ada = create(:person, tenant: @tenant, manager: @manager)
      structure.define_taxonomy([ { level_id: squads, name: "Squad" } ], effective_on: "2026-01-01")
      structure.create_unit(@payments, "Payments", level_id: squads, effective_on: "2026-01-01")
      handler.record_person(@owner.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "employed",
                                       title: "Lead", manager_id: @owners_manager.id)
      structure.add_unit_owner(@payments, @owner.id, effective_on: "2026-02-01")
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

  # Each reader with whether they may read a summary, then full mode.
  def readers
    { "a plain member" => [ context_for(@member), false, false ],
      "a member's manager who owns no unit" => [ context_for(@manager), false, false ],
      "a unit's owner" => [ context_for(@owner), true, false ],
      "the manager of a unit's owner" => [ context_for(@owners_manager), true, false ],
      "an Org Graph editor" => [ context_for(@editor, org_graph_editor: true), true, true ],
      "an admin" => [ context_for(@admin, role: :admin), true, true ] }
  end

  def call(operation, context, **params) = as_tenant { operation.call(context:, params:) }

  def units_view_refusal(context)
    error = assert_raises(Pundit::NotAuthorizedError) { call(Operations::OrgGraph::Units, context) }
    error.message
  end

  should "open summaries to those who may open the Units view, and full mode to admins and editors" do
    readers.each do |reader, (context, summary, full)|
      TOOLS.each do |tool, (operation, params)|
        if summary
          assert_not call(operation, context, **params).key?(:people), "#{tool}: #{reader}'s summary"
        else
          error = assert_raises(Pundit::NotAuthorizedError, "#{tool}: #{reader}'s summary") { call(operation, context, **params) }
          assert_equal units_view_refusal(context), error.message, "#{tool}: #{reader}'s summary"
        end

        if full
          assert call(operation, context, **params, mode: "full").key?(tool == "org_graph_as_of" ? :people : :changes), "#{tool}: #{reader}"
        else
          error = assert_raises(Pundit::NotAuthorizedError, "#{tool}: #{reader}") { call(operation, context, **params, mode: "full") }
          expected = summary ? Operations::OrgGraph::FullMode::REFUSAL : units_view_refusal(context)
          assert_equal expected, error.message, "#{tool}: #{reader}'s full mode"
        end
      end
    end
  end

  should "refuse a plain member the same way whatever the dates or unit" do
    context = context_for(@member)
    expected = units_view_refusal(context)
    asks = { "org_graph_as_of" => [ { date: "1999-01-01" }, { date: "2026-02-15", unit_id: @payments },
                                    { date: "2026-02-15", unit_id: SecureRandom.uuid_v7 } ],
             "org_graph_changes_between" => [ { from: "1999-01-01", to: "1999-01-02" }, { from: "2026-01-31", to: "2026-02-15" } ] }

    asks.each do |tool, params_list|
      operation = TOOLS.fetch(tool).first
      params_list.each do |params|
        error = assert_raises(Pundit::NotAuthorizedError, "#{tool} #{params}") { call(operation, context, **params) }
        assert_equal expected, error.message, "#{tool} #{params}"
      end
    end
  end

  should "show those the Units view admits the same units the Units list shows them" do
    [ context_for(@owner), context_for(@owners_manager) ].each do |context|
      listed = call(Operations::OrgGraph::Units, context)[:units].map { it[:id] }

      assert_equal listed.sort, call(Operations::OrgGraph::AsOf, context, date: Date.current.iso8601)[:units].map { it[:id] }.sort
    end
  end

  should "give an owner's summary no person id, on both tools" do
    person_ids = [ @member, @owner, @owners_manager, @manager, @editor, @admin, @ada ].map(&:id)
    context = context_for(@owner)

    TOOLS.each do |tool, (operation, params)|
      summary = call(operation, context, **params).to_json
      person_ids.each { assert_not_includes summary, it, tool }
    end
    assert_equal [ @payments ], call(Operations::OrgGraph::AsOf, context, date: "2026-02-15")[:structures].map { it[:unit_id] }
  end

  should "keep a unit's owners for full mode" do
    context = context_for(@admin, role: :admin)

    full = call(Operations::OrgGraph::AsOf, context, date: "2026-02-15", mode: "full")
    summary = call(Operations::OrgGraph::AsOf, context, date: "2026-02-15")

    assert_equal [ @owner.id ], full[:units].find { it[:id] == @payments }[:owner_ids]
    assert_not summary[:units].first.key?(:owner_ids)
  end
end
