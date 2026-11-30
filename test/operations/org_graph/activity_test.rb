# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::ActivityTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: @org[:ada])
      @member = create(:tenant_user, tenant: @tenant, role: :member)
    end
  end

  def context_for(tenant_user)
    AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)
  end

  def call(params, tenant_user: @admin)
    ActsAsTenant.with_tenant(@tenant) do
      Operations::OrgGraph::Activity.call(context: context_for(tenant_user), params:)
    end
  end

  def move_cyril_to_platform
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::CommandHandler.new(actor: context_for(@admin), cause_id: "request-1")
                              .move_membership(@org[:cyril].id, @org[:checkout], @org[:platform], effective_on: "2026-02-01")
    end
  end

  should "read the unit's groups newest first, each saying who, what, when and whether it can change back" do
    move_cyril_to_platform

    groups = call({ unit_id: @org[:platform] })[:groups]

    latest = groups.first
    assert_equal [ "Moved Cyril Moss in from Checkout", "Ada Quill", "2026-02-01", true ],
      latest.values_at(:summary, :by, :effective_on, :can_change_back)
    assert_equal [ "Moved Cyril Moss in from Checkout" ], latest[:parts].map { it[:description] }
    assert_equal [ "Added Brook Tamsin", "Added Ada Quill" ], groups[1..2].map { it[:parts].first[:description] }
    assert_equal "Espalia", groups[1][:by], "the system's own change reads as its provider"
  end

  should "give the reason a change can't be changed back" do
    created = call({ unit_id: @org[:platform] })[:groups].last

    assert_equal "Created the unit", created[:parts].first[:description]
    assert_not created[:can_change_back]
    assert_equal "Unit Created can't be changed back", created[:cannot_change_back_because]
  end

  should "page the feed and say when another page follows" do
    ActsAsTenant.with_tenant(@tenant) do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      26.times { |i| structure.rename_unit(@org[:platform], "Platform #{i}", effective_on: "2026-02-01") }
    end

    causes = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(@org[:platform]).distinct.count(:cause_id) }
    first = call({ unit_id: @org[:platform] })
    second = call({ unit_id: @org[:platform], page: 2 })

    assert_equal [ 25, true ], [ first[:groups].size, first[:next_page] ]
    assert_equal [ causes - 25, false ], [ second[:groups].size, second[:next_page] ]
    assert_empty first[:groups].map { it[:cause_id] } & second[:groups].map { it[:cause_id] }
  end

  should "refuse a unit the Org Graph doesn't hold" do
    assert_raises(Operations::Base::ParameterError) { call({ unit_id: SecureRandom.uuid_v7 }) }
  end

  should "refuse a member while the Org Graph is unfinished" do
    assert_raises(Pundit::NotAuthorizedError) { call({ unit_id: @org[:platform] }, tenant_user: @member) }
  end

  context "with no unit" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @brook = create(:tenant_user, tenant: @tenant, person: @org[:brook])
        @editor = create(:tenant_user, tenant: @tenant, person: @org[:cyril], org_graph_editor: true)
        grants = AccountGrants::CommandHandler.new
        grants.add(:org_graph_editor, @editor, already_held: true, effective_on: Date.new(2026, 11, 30))
        grants.add(:org_graph_editor, @brook, added_by_id: @org[:ada].id)
        grants.remove(:org_graph_editor, tenant_user_id: @brook.id, person_id: @org[:brook].id, removed_by_id: @org[:ada].id)
      end
    end

    should "read the organisation's own activity, which can't be changed back here" do
      result = call({})

      assert_nil result[:unit_id]
      assert_equal [ "Brook Tamsin is no longer an Org Graph editor", "Made Brook Tamsin an Org Graph editor",
                     "Cyril Moss was already an Org Graph editor on 30 Nov 2026" ], result[:groups].map { it[:summary] }
      assert_equal [ "Ada Quill", "Ada Quill", "Espalia" ], result[:groups].map { it[:by] }
      assert result[:groups].none? { it[:can_change_back] }
      assert_equal [ OrgGraph::ChangeBackHandler::GRANT ], result[:groups].map { it[:cannot_change_back_because] }.uniq
    end

    should "refuse a plain member, as for a unit" do
      assert_raises(Pundit::NotAuthorizedError) { call({}, tenant_user: @member) }
    end

    should "read for an Org Graph editor who isn't an admin" do
      assert_equal 3, call({}, tenant_user: @editor)[:groups].size
    end

    should "refuse to change a grant back" do
      entry = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_organisation.first }

      error = assert_raises(RuntimeError) do
        ActsAsTenant.with_tenant(@tenant) { OrgGraph::ChangeBackHandler.new(actor: context_for(@admin)).change_back(entry) }
      end
      assert_equal OrgGraph::ChangeBackHandler::GRANT, error.message
    end
  end

  context "with a reporting-line change above an owner" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @owner = create(:tenant_user, tenant: @tenant, person: @org[:brook])
        @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        @structure.add_unit_owner(@org[:checkout], @org[:brook].id, effective_on: "2026-01-05")
        manage(:brook, :ezra, "2026-01-05")
        manage(:brook, :ada, "2026-03-01")
      end
    end

    should "name whose line changed and who supplied it, for an admin, with nothing to change back" do
      group = line_groups(call({ unit_id: @org[:payments] })).sole
      part = group[:parts].sole

      assert_equal [ "Brook Tamsin's reporting line changed, so who may change this structure changed", "Espalia", "2026-03-01" ],
        group.values_at(:summary, :by, :effective_on)
      assert_equal [ @org[:brook].id, "Brook Tamsin", "Espalia" ], part.values_at(:person_id, :person_name, :by)
      assert_not part[:can_change_back]
      assert_equal OrgGraph::ActivityFeed::LINE_SET_HERE, part[:cannot_change_back_because]
    end

    should "say only that who may change it changed, for an owner who isn't an editor" do
      group = line_groups(call({ unit_id: @org[:payments] }, tenant_user: @owner)).sole
      part = group[:parts].sole

      assert_equal [ "Who may change this structure changed", nil, "2026-03-01" ], group.values_at(:summary, :by, :effective_on)
      assert_equal [ nil, nil, nil ], part.values_at(:person_id, :person_name, :by)
      assert_not_includes group.to_s, "Brook"
      assert_not_includes group.to_s, "Espalia"
    end

    should "never name or give the id of a forgotten owner, in either tier" do
      ActsAsTenant.with_tenant(@tenant) do
        @structure.add_unit_owner(@org[:payments], @org[:dot].id, effective_on: "2026-01-05")
        manage(:ezra, :cyril, "2026-01-05")
        manage(:dot, :ezra, "2026-01-05")
        manage(:ezra, :faye, "2026-04-01")
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).leave(@org[:dot].id, provider: "espalia", effective_on: "2026-06-01")
        OrgGraph::Forgetting.new(@tenant, hris: ForgottenMembershipHelpers::HrisShowingNobody.new([]))
                            .forget(@org[:dot].id, requested_by: context_for(@admin), before_due: true)
      end

      full = line_groups(call({ unit_id: @org[:payments] })).map { it[:parts] }.flatten
      short = line_groups(call({ unit_id: @org[:payments] }, tenant_user: @owner)).map { it[:parts] }.flatten

      forgotten = full.find { it[:description].include?("former member") }
      assert_equal "The reporting line above a former member changed, so who may change this structure changed", forgotten[:description]
      assert_nil forgotten[:person_id]
      assert_nil forgotten[:person_name]
      assert_not_includes (full + short).to_s, @org[:dot].id
      assert short.none? { it[:description].include?("former member") }
    end

    should "give a change that reached two owners a part for each, with its own id" do
      ActsAsTenant.with_tenant(@tenant) do
        @structure.add_unit_owner(@org[:payments], @org[:dot].id, effective_on: "2026-01-05")
        manage(:dot, :ada, "2026-01-05")
        manage(:ada, :ezra, "2026-01-05")
        manage(:ada, :cyril, "2026-04-01")
      end
      group = line_groups(call({ unit_id: @org[:payments] })).find { it[:effective_on] == "2026-04-01" }
      ids = group[:parts].map { it[:id] }

      assert_equal [ "Brook Tamsin", "Dot Fennick" ], group[:parts].map { it[:person_name] }.sort
      assert_equal ids.uniq, ids
    end

    should "show the owner each same-day change in its own place when the Org Graph learned them apart" do
      travel 1.hour
      ActsAsTenant.with_tenant(@tenant) do
        manage(:ada, :dot, "2026-01-05")
        manage(:ada, :ezra, "2026-03-01")
      end

      short = line_groups(call({ unit_id: @org[:payments] }, tenant_user: @owner))

      assert_equal 2, short.size
      assert_equal [ "2026-03-01" ], short.map { it[:effective_on] }.uniq
    end

    should "refuse to change a derived entry back, by its id or by its cause" do
      group = line_groups(call({ unit_id: @org[:payments] })).sole
      ActsAsTenant.with_tenant(@tenant) do
        error = assert_raises(Operations::Base::ParameterError) do
          Operations::OrgGraph::ChangeBack.call(context: context_for(@admin), params: { entry_id: group[:parts].sole[:id] })
        end
        assert_equal "entry_id names no activity entry", error.message
        assert_no_difference -> { OrgUnitActivity.count } do
          error = assert_raises(Operations::Base::ParameterError) do
            Operations::OrgGraph::ChangeBackGroup.call(context: context_for(@admin), params: { cause_id: group[:cause_id] })
          end
          assert_equal "Nothing to change back", error.message
        end
      end
      assert_equal 1, line_groups(call({ unit_id: @org[:payments] })).size
    end

    should "show each change once, on the page whose span learned it" do
      ActsAsTenant.with_tenant(@tenant) do
        26.times { |i| @structure.rename_unit(@org[:payments], "Payments #{i}", effective_on: "2026-04-01") }
      end

      first = call({ unit_id: @org[:payments] })
      second = call({ unit_id: @org[:payments], page: 2 })

      assert_empty line_groups(first)
      assert_equal 1, line_groups(second).size
      older = second[:groups].index(line_groups(second).sole)
      assert_equal "Added Dot Fennick", second[:groups][older + 1][:summary], "it sits among the groups by when it was learned"
    end

    should "read the changes in a fixed number of queries, however many there are" do
      before = count_queries { call({ unit_id: @org[:payments] }) }
      manage(:brook, :cyril, "2026-04-01")
      manage(:ezra, :dot, "2026-01-05")
      manage(:cyril, :ezra, "2026-01-05")
      manage(:cyril, :faye, "2026-05-01")
      result = nil

      assert_equal before, count_queries { result = call({ unit_id: @org[:payments] }) }
      assert_equal 3, line_groups(result).size
    end
  end

  def manage(person, manager, on)
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .apply_facts(@org[person].id, provider: "espalia", effective_on: on, manager_id: @org[manager].id)
    end
  end

  def line_groups(result) = result[:groups].select { it[:parts].first[:event_type] == "ReportingLineChanged" }

  def count_queries(&)
    count = 0
    counter = ->(event) { count += 1 unless event.payload[:name] == "SCHEMA" || event.payload[:cached] }
    ActiveRecord::Base.uncached { ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &) }
    count
  end
end
