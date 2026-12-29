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

  should "leave out a group whose entries are gone by the time they're read, inside a transaction already open" do
    move_cyril_to_platform
    read_groups = OrgUnitActivity.method(:groups)
    dropped_by_rebuild = lambda do |unit_id, causes|
      OrgUnitActivity.where(cause_id: "request-1").delete_all
      read_groups.call(unit_id, causes)
    end

    groups = OrgUnitActivity.stub(:groups, dropped_by_rebuild) { call({ unit_id: @org[:platform] })[:groups] }

    assert_equal [ "Added Brook Tamsin", "Added Ada Quill", "Created the unit" ], groups.map { it[:parts].first[:description] }
  end

  should "read a page from one repeatable-read snapshot when no transaction is open" do
    isolations = []
    inside = false
    snapshot = lambda do |**options, &block|
      isolations << options[:isolation]
      inside = true
      block.call
    ensure
      inside = false
    end
    outside = []
    watch = ->(*, payload) { outside << payload[:sql] if !inside && payload[:sql].match?(/org_unit_activities|org_fact_periods/) }

    groups = ActiveSupport::Notifications.subscribed(watch, "sql.active_record") do
      OrgUnitActivity.connection.stub(:transaction_open?, false) do
        OrgUnitActivity.stub(:transaction, snapshot) { call({ unit_id: @org[:platform] })[:groups] }
      end
    end

    assert_equal [ :repeatable_read ], isolations
    assert_empty outside, "every activity and reporting-line read runs in the snapshot"
    assert_not_empty groups
  end

  should "read the page again after its snapshot fails to commit" do
    feed = ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@org[:platform]), actor: context_for(@admin))
    end
    snapshots = 0
    failing_commit = lambda do |**, &block|
      block.call
      raise ActiveRecord::ConnectionFailed, "commit failed"
    end
    counting = lambda do |**, &block|
      snapshots += 1
      block.call
    end

    ActsAsTenant.with_tenant(@tenant) do
      OrgUnitActivity.connection.stub(:transaction_open?, false) do
        OrgUnitActivity.stub(:transaction, failing_commit) { assert_raises(ActiveRecord::ConnectionFailed) { feed.items } }
        OrgUnitActivity.stub(:transaction, counting) { assert_not_empty feed.items }
      end
    end

    assert_equal 1, snapshots, "a failed snapshot leaves nothing cached"
  end

  should "name a type added after a snapshot that failed to commit" do
    structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    crew = SecureRandom.uuid_v7
    feed = ActsAsTenant.with_tenant(@tenant) do
      structure.change_unit_kind(@org[:platform], @org[:squad], effective_on: "2026-02-01")
      OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@org[:platform]), actor: context_for(@admin))
    end
    failing_commit = lambda do |**, &block|
      block.call
      raise ActiveRecord::ConnectionFailed, "commit failed"
    end

    ActsAsTenant.with_tenant(@tenant) do
      OrgUnitActivity.connection.stub(:transaction_open?, false) do
        OrgUnitActivity.stub(:transaction, failing_commit) { assert_raises(ActiveRecord::ConnectionFailed) { feed.items } }
      end
      structure.add_level(crew, "Crew", effective_on: "2026-02-02")
      structure.change_unit_kind(@org[:platform], crew, effective_on: "2026-02-02")

      assert_equal "Changed its type from Squad to Crew", feed.items.first.parts.first.description
    end
  end

  should "name who a retirement's change back would leave out, and nobody for a change that leaves no one out" do
    ActsAsTenant.with_tenant(@tenant) do
      people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      people.set_membership(@org[:ada].id, @org[:payments], provider: "espalia", effective_on: "2026-02-01", allocation: 0.5)
      OrgGraph::StructureCommandHandler.new(actor: context_for(@admin), cause_id: "retire-payments")
                                       .retire_unit(@org[:payments], effective_on: "2026-03-01")
      people.leave(@org[:ada].id, provider: "espalia", effective_on: "2026-03-10")
    end

    groups = call({ unit_id: @org[:payments] })[:groups]

    retirement = groups.find { it[:cause_id] == "retire-payments" }
    assert_equal "Ada Quill will stay out, as they weren't here on every day since.", retirement[:left_out_on_change_back]
    assert_nil groups.find { it[:cause_id] != "retire-payments" }[:left_out_on_change_back]

    ActsAsTenant.with_tenant(@tenant) { OrgGraph::ChangeBackHandler.new(actor: context_for(@admin)).change_back_group("retire-payments") }
    parts = call({ unit_id: @org[:payments] })[:groups].find { it[:cause_id] == "retire-payments" }[:parts]
    ada_end = parts.find { it[:event_type] == "MembershipEnded" && it[:person_id] == @org[:ada].id }
    assert_equal [ true, false ], ada_end.values_at(:stayed_out, :changed_back)
    assert parts.reject { it.equal?(ada_end) }.none? { it[:stayed_out] }

    manager = ActsAsTenant.with_tenant(@tenant) do
      @org[:dot].update!(manager: create(:person, tenant: @tenant))
      create(:tenant_user, tenant: @tenant, role: :member, person: @org[:dot].manager)
    end
    read = call({ unit_id: @org[:payments] }, tenant_user: manager)[:groups].flat_map { it[:parts] }
    reader_end = read.find { it[:event_type] == "MembershipEnded" && it[:person_id] == @org[:ada].id }
    assert_equal [ false, false ], reader_end.values_at(:stayed_out, :changed_back), "a reader learns the removal stands, not why"
    assert read.none? { it[:description].include?("every day since") || it[:description].include?("stayed out") }
  end

  should "give the reason a change can't be changed back" do
    created = call({ unit_id: @org[:platform] })[:groups].last

    assert_equal "Created the unit", created[:parts].first[:description]
    assert_not created[:can_change_back]
    assert_equal "Platform has changed since it was created, so its creation can't be changed back", created[:cannot_change_back_because]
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

  should "page a unit with no reporting-line changes exactly as its groups alone page" do
    ActsAsTenant.with_tenant(@tenant) do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      freeze_time
      30.times { |i| structure.rename_unit(@org[:platform], "Platform #{i}", effective_on: "2026-02-01") }
    end

    pages = [ 1, 2, 3 ].map { call({ unit_id: @org[:platform], page: it }) }
    alone = ActsAsTenant.with_tenant(@tenant) { [ 1, 2, 3 ].map { OrgUnitActivity.feed(@org[:platform], page: it).map(&:cause_id) } }
    causes = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(@org[:platform]).distinct.count(:cause_id) }

    assert_equal alone, pages.map { |page| page[:groups].map { it[:cause_id] } }
    assert_equal [ 1, 2, 3 ].map { causes > it * 25 }, pages.map { it[:next_page] }
  end

  should "page the organisation's activity as its groups alone page" do
    ActsAsTenant.with_tenant(@tenant) do
      grants = AccountGrants::CommandHandler.new
      30.times { grants.add(:org_graph_editor, create(:tenant_user, tenant: @tenant)) }
    end

    pages = [ 1, 2 ].map { call({ page: it }) }
    alone = ActsAsTenant.with_tenant(@tenant) { [ 1, 2 ].map { OrgUnitActivity.feed(nil, page: it).map(&:cause_id) } }

    assert_equal alone, pages.map { |page| page[:groups].map { it[:cause_id] } }
    assert_equal [ true, false ], pages.map { it[:next_page] }
  end

  should "read only the organisation's page and one more cause, however deep the page" do
    reads = []
    collect = ->(event) { reads << event.payload if event.payload[:sql].match?(/GROUP BY .*cause_id/) }
    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") { call({ page: 3 }) }

    assert_equal({ "LIMIT" => 26, "OFFSET" => 50 }, reads.sole[:binds].to_h { [ it.name, it.value ] }.slice("LIMIT", "OFFSET"))
  end

  should "refuse a page past the last, however large, and read the last" do
    last = OrgGraph::ActivityFeed::MAX_PAGE

    [ last + 1, 2**63 ].each do |page|
      error = assert_raises(Operations::Base::ParameterError) { call({ unit_id: @org[:platform], page: }) }
      assert_equal "page must be at most #{last}", error.message
    end
    assert_equal last, call({ unit_id: @org[:platform], page: last })[:page]
  end

  should "offer no next page on the last page a reader may ask for" do
    ActsAsTenant.with_tenant(@tenant) do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      26.times { |i| structure.rename_unit(@org[:platform], "Platform #{i}", effective_on: "2026-02-01") }
      grants = AccountGrants::CommandHandler.new
      26.times { grants.add(:org_graph_editor, create(:tenant_user, tenant: @tenant)) }
    end

    assert_equal [ true, true ], [ call({ unit_id: @org[:platform] })[:next_page], call({})[:next_page] ]
    stub_const(OrgGraph::ActivityFeed, :MAX_PAGE, 1) do
      assert_equal [ false, false ], [ call({ unit_id: @org[:platform] })[:next_page], call({})[:next_page] ]
    end
  end

  should "refuse a unit the Org Graph doesn't hold" do
    assert_raises(Operations::Base::ParameterError) { call({ unit_id: SecureRandom.uuid_v7 }) }
  end

  should "read a retired unit's activity under the same right as a live one's (#790)" do
    manager = ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .retire_unit(@org[:payments], effective_on: "2026-02-01")
      @org[:dot].update!(manager: create(:person, tenant: @tenant))
      create(:tenant_user, tenant: @tenant, role: :member, person: @org[:dot].manager)
    end

    groups = call({ unit_id: @org[:payments] }, tenant_user: manager)[:groups]

    assert_equal "Removed 1 person and retired the unit", groups.first[:summary]
    assert_raises(Pundit::NotAuthorizedError) { call({ unit_id: @org[:payments] }, tenant_user: @member) }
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

  context "with someone marked as left" do
    setup do
      @tenant.update_columns(org_graph_people_projected_at: Time.current)
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::CommandHandler.new(actor: context_for(@admin)).mark_left(@org[:brook].id, effective_on: Date.new(2026, 12, 1))
      end
    end

    should "say who marked whom as left in the organisation's activity, which marking them again undoes" do
      group = call({})[:groups].sole

      assert_equal [ "Marked Brook Tamsin as left on 1 Dec 2026", "Ada Quill" ], group.values_at(:summary, :by)
      assert_not group[:can_change_back]
      assert_equal OrgGraph::ChangeBackHandler::STATUS, group[:cannot_change_back_because]
    end

    should "refuse to change back the one membership a leaving ended, on the feed and by its id" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::CommandHandler.new(actor: context_for(@admin)).mark_left(@org[:cyril].id, effective_on: Date.new(2026, 12, 1))
      end

      removed = call({ unit_id: @org[:checkout] })[:groups].find { it[:summary] == "Removed Cyril Moss" }

      assert_not removed[:can_change_back]
      assert_equal OrgGraph::ChangeBackHandler::STATUS, removed[:cannot_change_back_because]
      error = assert_raises(Operations::Base::ParameterError) do
        ActsAsTenant.with_tenant(@tenant) do
          Operations::OrgGraph::ChangeBack.call(context: context_for(@admin), params: { entry_id: removed[:parts].sole[:id] })
        end
      end
      assert_equal OrgGraph::ChangeBackHandler::STATUS, error.message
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

    should "show the owner one entry for same-day changes in a row, however far apart they were learned" do
      travel 1.hour
      ActsAsTenant.with_tenant(@tenant) do
        manage(:ada, :dot, "2026-01-05")
        manage(:ada, :ezra, "2026-03-01")
      end
      latest = ActsAsTenant.with_tenant(@tenant) { OrgGraph::ReportingLineChanges.new(unit: OrgUnit.find(@org[:payments]), limit: 10).to_a }

      short = line_groups(call({ unit_id: @org[:payments] }, tenant_user: @owner)).sole

      assert_equal [ 2, 1 ], [ latest.size, short[:parts].size ]
      assert_equal [ "2026-03-01", latest.map(&:learned_at).max.iso8601 ], short.values_at(:effective_on, :learned_at)
    end

    should "keep the owner's entries apart for changes on different days" do
      travel 1.hour
      manage(:brook, :cyril, "2026-04-01")

      short = line_groups(call({ unit_id: @org[:payments] }, tenant_user: @owner))

      assert_equal %w[2026-04-01 2026-03-01], short.map { it[:effective_on] }
      assert_equal short.map { it[:cause_id] }.uniq, short.map { it[:cause_id] }
    end

    should "give the owner two entries, each its own id, for same-day runs a change on another day splits" do
      ActsAsTenant.with_tenant(@tenant) { @structure.add_unit_owner(@org[:payments], @org[:dot].id, effective_on: "2026-01-05") }
      manage(:dot, :ezra, "2026-01-05")
      travel 1.hour
      manage(:brook, :cyril, "2026-04-01")
      travel 1.hour
      manage(:dot, :cyril, "2026-03-01")

      short = line_groups(call({ unit_id: @org[:payments] }, tenant_user: @owner))

      assert_equal %w[2026-03-01 2026-04-01 2026-03-01], short.first(3).map { it[:effective_on] }
      assert_equal short.map { it[:cause_id] }.uniq, short.map { it[:cause_id] }
    end

    should "give the owner an opaque handle that names no event or person, the same on every read" do
      ActsAsTenant.with_tenant(@tenant) do
        @structure.add_unit_owner(@org[:payments], @org[:dot].id, effective_on: "2026-01-05")
        manage(:dot, :ezra, "2026-01-05")
        manage(:dot, :cyril, "2026-03-01")
      end
      ids = ActsAsTenant.with_tenant(@tenant) do
        Rails.configuration.event_store.read.to_a.map(&:event_id) + OrgFactPeriod.pluck(:event_id) + Person.pluck(:id)
      end.compact.uniq

      first, again = 2.times.map { line_groups(call({ unit_id: @org[:payments] }, tenant_user: @owner)).sole }
      json = first.to_json

      assert_equal first, again
      assert_match(/\Areporting-line-\h{16}\z/, first[:cause_id])
      assert_empty ids.select { json.include?(it) }
      assert_not_includes json, "provider"
      first[:parts].each { |part| assert_equal [ nil, nil, nil ], part.values_at(:person_id, :person_name, :by) }
      assert_nil first[:by]
    end

    should "give each person one event changed an entry of their own, in a stable order across a page break" do
      ActsAsTenant.with_tenant(@tenant) do
        @structure.add_unit_owner(@org[:payments], @org[:dot].id, effective_on: "2026-01-05")
        manage(:dot, :ezra, "2026-01-05")
        manage(:dot, :cyril, "2026-03-01")
        brooks = OrgFactPeriod.where(subject_id: @org[:brook].id, fact: "manager", effective_from: "2026-03-01").pick(:event_id, :learned_at)
        OrgFactPeriod.where(subject_id: @org[:dot].id, fact: "manager", effective_from: "2026-03-01")
                     .update_all(event_id: brooks.first, learned_at: brooks.last)
      end
      travel 1.hour
      ActsAsTenant.with_tenant(@tenant) do
        23.times { |i| @structure.rename_unit(@org[:payments], "Payments #{i}", effective_on: "2026-04-01") }
      end

      reads = 2.times.map { [ 1, 2 ].map { call({ unit_id: @org[:payments], page: it }) } }
      first, second = reads.first
      lines = line_groups(first) + line_groups(second)

      assert_equal reads.first, reads.last
      assert_equal [ 1, 1 ], [ line_groups(first).size, line_groups(second).size ]
      assert_equal first[:groups].last, line_groups(first).sole
      assert_equal second[:groups].first, line_groups(second).sole
      assert_equal [ "Brook Tamsin", "Dot Fennick" ], lines.map { it[:parts].sole[:person_name] }.sort
      assert_equal lines.map { it[:cause_id] }.uniq, lines.map { it[:cause_id] }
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

    should "count changes toward the page, and page through them" do
      28.times do |i|
        travel 1.minute
        manage(:brook, i.even? ? :cyril : :ada, "2026-04-#{format('%02d', i + 1)}")
      end

      first, second = [ 1, 2 ].map { call({ unit_id: @org[:payments], page: it }) }
      everything = ActsAsTenant.with_tenant(@tenant) { OrgUnitActivity.for_unit(@org[:payments]).distinct.count(:cause_id) } + 29

      assert_equal [ 25, 25, true ], [ first[:groups].size, line_groups(first).size, first[:next_page] ]
      assert_equal [ everything - 25, false ], [ second[:groups].size, second[:next_page] ]
      ids = (first[:groups] + second[:groups]).map { it[:cause_id] }
      assert_equal ids.uniq, ids
    end

    should "put a group before a change learned at the same moment, and show each once across a page break" do
      travel 1.hour
      freeze_time
      manage(:brook, :cyril, "2026-04-01")
      ActsAsTenant.with_tenant(@tenant) do
        25.times { |i| @structure.rename_unit(@org[:payments], "Payments #{i}", effective_on: "2026-04-01") }
      end

      first, second = [ 1, 2 ].map { call({ unit_id: @org[:payments], page: it }) }

      assert_empty line_groups(first)
      assert_equal [ "2026-04-01", "2026-03-01" ], line_groups(second).map { it[:effective_on] }
      assert_equal "2026-04-01", second[:groups].first[:effective_on]
      ids = (first[:groups] + second[:groups]).map { it[:cause_id] }
      assert_equal ids.uniq, ids
    end

    should "merge an owner's same-date changes learned together before cutting the page" do
      travel 1.hour
      freeze_time
      ActsAsTenant.with_tenant(@tenant) { @structure.add_unit_owner(@org[:payments], @org[:dot].id, effective_on: "2026-01-05") }
      manage(:dot, :ezra, "2026-01-05")
      travel 1.minute
      manage(:brook, :cyril, "2026-04-01")
      manage(:dot, :ada, "2026-04-01")
      travel 1.minute
      ActsAsTenant.with_tenant(@tenant) do
        24.times { |i| @structure.rename_unit(@org[:payments], "Payments #{i}", effective_on: "2026-04-01") }
      end

      first = call({ unit_id: @org[:payments] }, tenant_user: @owner)

      assert_equal [ 25, true ], [ first[:groups].size, first[:next_page] ]
      assert_equal [ "Who may change this structure changed" ], line_groups(first).map { it[:summary] }
      full = [ 1, 2 ].flat_map { line_groups(call({ unit_id: @org[:payments], page: it })) }
      assert_equal 2, full.count { it[:effective_on] == "2026-04-01" }, "a full reader sees each change"
    end

    should "fold the forgotten owners one change reached into one part" do
      ActsAsTenant.with_tenant(@tenant) do
        handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        manage(:ezra, :cyril, "2026-01-05")
        %i[dot faye].each do |owner|
          @structure.add_unit_owner(@org[:payments], @org[owner].id, effective_on: "2026-01-05")
          manage(owner, :ezra, "2026-01-05")
        end
        manage(:ezra, :ada, "2026-04-01")
        %i[dot faye].each do |owner|
          handler.leave(@org[owner].id, provider: "espalia", effective_on: "2026-06-01")
          OrgGraph::Forgetting.new(@tenant, hris: ForgottenMembershipHelpers::HrisShowingNobody.new([]))
                              .forget(@org[owner].id, requested_by: context_for(@admin), before_due: true)
        end
      end

      parts = line_groups(call({ unit_id: @org[:payments] })).find { it[:effective_on] == "2026-04-01" }[:parts]
      ids = parts.map { it[:id] }

      assert_equal [ [ nil, "The reporting line above a former member changed, so who may change this structure changed" ] ],
        parts.map { it.values_at(:person_name, :description) }
      assert_not_includes ids.join, @org[:dot].id
      assert_not_includes ids.join, @org[:faye].id
    end

    should "name who supplies reporting lines now in the reason it can't change back" do
      ActsAsTenant.with_tenant(@tenant) do
        @org[:brook].update_columns(external_id: "hibob-brook", hris_source: "hibob")
        @structure.set_fact_provider("manager", "hibob", effective_on: "2026-04-01")
      end

      part = line_groups(call({ unit_id: @org[:payments] })).sole[:parts].sole

      assert_equal [ "Espalia", "HiBob supplies reporting lines. Change it there." ], part.values_at(:by, :cannot_change_back_because)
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

    should "list the unit's groups without its reporting-line changes when they take too long to read" do
      assert_equal false, call({ unit_id: @org[:payments] })[:reporting_lines_unavailable]
      connection = ActiveRecord::Base.connection
      timeout = connection.select_value("SHOW statement_timeout")
      result = nil

      with_slow_reporting_lines do
        assert_error_reported(ActiveRecord::QueryCanceled) { result = call({ unit_id: @org[:payments] }) }
      end

      assert result[:reporting_lines_unavailable]
      assert_empty line_groups(result)
      assert_includes result[:groups].map { it[:summary] }, "Created the unit"
      assert connection.transaction_open?, "it ran inside the test's own transaction"
      assert_equal timeout, connection.select_value("SHOW statement_timeout"), "the shorter timeout ended with the read"
      assert_equal 1, connection.select_value("SELECT 1"), "the transaction around it is still usable"
    end

    should "offer no later page, and show none, when the reporting-line changes take too long to read" do
      ActsAsTenant.with_tenant(@tenant) { 26.times { |i| @structure.rename_unit(@org[:payments], "Payments #{i}", effective_on: "2026-04-01") } }
      first = with_slow_reporting_lines { Rails.error.stub(:report, nil) { call({ unit_id: @org[:payments] }) } }
      second = with_slow_reporting_lines { Rails.error.stub(:report, nil) { call({ unit_id: @org[:payments], page: 2 }) } }

      assert_equal [ true, false, false ], first.values_at(:reporting_lines_unavailable, :page_unavailable, :next_page)
      assert_equal 25, first[:groups].size
      assert_equal [ true, true, false, [] ], second.values_at(:reporting_lines_unavailable, :page_unavailable, :next_page, :groups)
    end

    should "fall back when the reporting-line statements together outlast the budget, though each alone would not" do
      one, two = [ 1, 2 ].map do |statements|
        with_slow_reporting_lines(statements:, seconds: 0.6, budget: 1.0) do
          Rails.error.stub(:report, nil) { call({ unit_id: @org[:payments] }) }
        end
      end

      assert_equal false, one[:reporting_lines_unavailable]
      assert two[:reporting_lines_unavailable]
    end

    should "run no statement once the budget is spent" do
      sleeps = []
      collect = ->(event) { sleeps << event if event.payload[:sql].include?("pg_sleep") }
      result = with_slow_reporting_lines(seconds: 0, budget: 0) do
        ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
          Rails.error.stub(:report, nil) { call({ unit_id: @org[:payments] }) }
        end
      end

      assert_empty sleeps
      assert result[:reporting_lines_unavailable]
    end

    should "raise any error but a timeout from reading reporting-line changes" do
      broken = Class.new { def each = raise(ActiveRecord::StatementInvalid, "broken") }.new

      OrgGraph::ReportingLineChanges.stub(:new, broken) do
        assert_raises(ActiveRecord::StatementInvalid) { call({ unit_id: @org[:payments] }) }
      end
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

    should "read a later page in a fixed number of queries, however many changes it holds" do
      ActsAsTenant.with_tenant(@tenant) do
        26.times { |i| @structure.rename_unit(@org[:payments], "Payments #{i}", effective_on: "2026-04-01") }
      end
      before = count_queries { call({ unit_id: @org[:payments], page: 2 }) }
      travel_to(1.year.ago) do
        manage(:ezra, :dot, "2026-01-05")
        manage(:ezra, :faye, "2026-02-01")
        manage(:ezra, :cyril, "2026-02-15")
      end
      result = nil

      assert_equal before, count_queries { result = call({ unit_id: @org[:payments], page: 2 }) }
      assert_equal 3, line_groups(result).size, "the changes learned earliest land on the last page"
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
