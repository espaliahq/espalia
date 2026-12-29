# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class Hris::LevelMirrorTest < ActiveSupport::TestCase
  include RebuildLock

  Reading = Struct.new(:values) do
    def field_value(field_id, kind:) = values.fetch(field_id, Hris::FieldValue.withheld)
  end

  TODAY = Date.new(2026, 11, 13)

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @division = SecureRandom.uuid_v7
    @team = SecureRandom.uuid_v7
    @structure.claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
    @structure.define_taxonomy([ { level_id: @division, name: "Division" }, { level_id: @team, name: "Team" } ],
                               effective_on: "2026-01-01")
    @structure.set_level_provider(@division, "hibob", field: "work.division", effective_on: "2026-01-01")
    @structure.set_level_provider(@team, "hibob", field: "work.department", effective_on: "2026-01-01")
    @catalogue = [ division_field(%w[d1 Product], %w[d2 Platform]), team_field(%w[t1 Payments], %w[t2 Search]) ]
    @staff = Array.new(3) { |index| recorded_person("hb-#{index}") }
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  context "while the units or members are rebuilt" do
    should "refuse to mirror while the members are rebuilt, writing nothing until it is done" do
      before = Rails.configuration.event_store.read.backward.limit(1).first.event_id
      while_rebuilding(@tenant, OrgGraph::Projections::Members) do
        assert_raises(ProjectionVersion::Rebuilding) { mirror(@staff[0] => { division: "d1", team: "t1" }) }
        assert_empty Rails.configuration.event_store.read.from(before).to_a
        replay(@tenant, OrgGraph::Projections::Members)
      end

      mirror(@staff[0] => { division: "d1", team: "t1" })

      assert_equal unit("work.department/t1").id, team_membership(@staff[0]).unit_id
    end

    should "refuse to mirror levels it was given while the units are rebuilt" do
      levels = Hris::LevelMirror.levels("hibob")
      while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
        assert_raises(ProjectionVersion::Rebuilding) { mirror_with({ @staff[0] => { division: "d1", team: "t1" } }, levels:) }
      end
    end
  end

  context "a sync whose HRIS account changes" do
    should "write no more units or memberships once another account is saved between two commands" do
      adapter = Hris::Hibob::Adapter.new(Tenant.find(@tenant.id))
      writes = 0
      writing = lambda do |**options, &write|
        Tenant.where(id: @tenant.id).update_all(hris_credentials: { "service_user_id" => "another-service-user" }) if options[:skipped_as] != :mirror_groups && (writes += 1) == 2
        adapter.send(:writing_as_began, **options, &write)
      end

      result = mirror_with({ @staff[0] => { division: "d1", team: "t1" } }, writing:)

      assert unit("work.division/d1")
      assert_nil OrgUnit.find_by(external_ref: "work.department/t1")
      assert_nil team_membership(@staff[0])
      assert_equal 1, result[:org_graph_events]
      assert_operator writes, :>, 2
    end

    should "list no unit it skipped, as split or inside a structure" do
      mirror(@staff[0] => { division: "d1" }, @staff[1] => { division: "d2" })
      declare_lane(unit("work.division/d1").id)
      writing = lambda do |**options, &write|
        Tenant.where(id: @tenant.id).update_all(hris_credentials: { "service_user_id" => "another-service-user" })
        @adapter.send(:writing_as_began, **options, &write)
      end
      @adapter = Hris::Hibob::Adapter.new(Tenant.find(@tenant.id))

      result = mirror_with({ @staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2", team: "t2" },
                             @staff[2] => { division: "d1", team: "t2" } }, writing:)

      assert_empty result[:split_units]
      assert_empty result[:units_in_structures]
      assert_not HrisSyncIssue.exists?
    end

    should "store no parent proposal, and drop none it holds, once another account is saved" do
      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d1", team: "t2" })
      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2", team: "t2" })
      held = HrisUnitParentProposal.sole

      mirror_with({ @staff[0] => { division: "d2", team: "t1" }, @staff[1] => { division: "d1" } }, writing: changing_account)

      assert_equal [ held ], HrisUnitParentProposal.all
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "count a new account's first reading of a parent as the first of two" do
      @tenant.update_hris!(settings: { provider: "hibob" }, service_user_id: "svc-1", api_token: "tok-old")
      platform = { division: "d2", team: "t1" }
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => platform)

      @tenant.update_hris!(service_user_id: "svc-2", api_token: "tok-new")
      mirror(@staff[0] => platform)

      assert_equal unit("work.division/d2").id, HrisUnitParentProposal.sole.parent_id
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "leave no parent proposal behind a run of the old account still going when another is saved" do
      @tenant.update_hris!(settings: { provider: "hibob" }, service_user_id: "svc-1", api_token: "tok-old")
      platform = { division: "d2", team: "t1" }
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => platform)

      mirror_with({ @staff[0] => platform }, writing: changing_account { Tenant.find(@tenant.id).update_hris!(service_user_id: "svc-2", api_token: "tok-new") })

      assert_not HrisUnitParentProposal.exists?
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "move no unit on a proposal a save mid-run forgot, though the account is back" do
      platform = { division: "d2", team: "t1" }
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => platform)
      forgot = false
      forget_once = lambda do |**_options, &write|
        HrisUnitParentProposal.delete_all unless forgot
        forgot = true
        write.call
      end

      mirror_with({ @staff[0] => platform }, writing: forget_once)

      assert_not HrisUnitParentProposal.exists?
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "store a different parent as the first of two when a save mid-run forgot the proposal" do
      proposing_platform
      data = { division: "d3", team: "t1" }

      mirror_with({ @staff[0] => data }, writing: once { HrisUnitParentProposal.delete_all })

      proposal = HrisUnitParentProposal.sole
      assert_equal [ unit("work.division/d3").id, TODAY ], [ proposal.parent_id, proposal.first_seen_on ]
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "store no parent for a level handed back mid-run that held a proposal" do
      proposing_platform

      result = mirror_with({ @staff[0] => { division: "d3", team: "t1" } }, writing: before_group(2) { hand_back_team })

      assert_not HrisUnitParentProposal.exists?
      assert_empty result[:errors]
    end

    should "store no first parent reading for a level handed back mid-run" do
      @catalogue = [ division_field(%w[d1 Product], %w[d2 Platform], %w[d3 Data]), team_field(%w[t1 Payments], %w[t2 Search]) ]
      mirror(@staff[0] => { division: "d1", team: "t1" })

      result = mirror_with({ @staff[0] => { division: "d3", team: "t1" } }, writing: before_group(2) { hand_back_team })

      assert_not HrisUnitParentProposal.exists?
      assert_empty result[:errors]
    end

    should "keep no proposal for a unit whose new parent reading could not be stored" do
      proposing_platform
      failed = false
      failing_once = lambda do |**options, &write|
        raise ActiveRecord::Deadlocked, "deadlock detected" if options[:skipped_as] == :mirror_rows && !failed && (failed = true)

        write.call
      end

      result = mirror_with({ @staff[0] => { division: "d3", team: "t1" } }, writing: failing_once)

      assert_equal [ "deadlock detected" ], result[:errors].map { it[:error] }
      assert_not HrisUnitParentProposal.exists?
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "keep the one proposal another run stored after a save forgot this run's" do
      proposing_platform
      theirs = nil
      stored_by_another = once do
        HrisUnitParentProposal.delete_all
        theirs = HrisUnitParentProposal.create!(unit_id: unit("work.department/t1").id, parent_id: unit("work.division/d2").id, first_seen_on: TODAY)
      end

      mirror_with({ @staff[0] => { division: "d3", team: "t1" } }, writing: stored_by_another)

      assert_equal [ theirs ], HrisUnitParentProposal.all
      assert_equal unit("work.division/d2").id, HrisUnitParentProposal.sole.parent_id
    end

    should "replace no in-structure issue once another account is saved" do
      replaced = false

      HrisSyncIssue.stub(:replace_in_structure, ->(**) { replaced = true }) do
        mirror_with({ @staff[0] => { division: "d1", team: "t1" } }, writing: changing_account)
      end

      assert_not replaced
    end
  end

  context "units" do
    should "create a unit for each value someone holds, under the parent its people share" do
      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d1", team: "t1" })

      payments = unit("work.department/t1")
      assert_equal "Payments", payments.name
      assert_equal unit("work.division/d1").id, payments.parent_id
      assert_nil OrgUnit.find_by(external_ref: "work.department/t2")
    end

    should "rename a unit when its list item is renamed" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      @catalogue[1] = team_field(%w[t1 Payouts])
      mirror(@staff[0] => { division: "d1", team: "t1" })

      assert_equal "Payouts", unit("work.department/t1").name
    end

    should "rename a unit nobody holds when its list item is renamed" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d1", team: "t2" })
      @catalogue[1] = team_field(%w[t1 Payouts], %w[t2 Search])
      mirror(@staff[0] => { division: "d1", team: "t2" })

      assert_equal "Payouts", unit("work.department/t1").name
    end

    should "retire a unit whose list item is archived, ending what it held" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      @catalogue[1] = team_field(%w[t2 Search])
      mirror(@staff[0] => { division: "d1", team: "t1" })

      assert_not OrgUnit.live.exists?(external_ref: "work.department/t1")
      assert_not OrgMembership.in_live_units.exists?(person_id: @staff[0].id, unit_id: OrgUnit.where(level_id: @team))
    end

    should "keep a text unit nobody is seen holding while a record can't be read" do
      @catalogue = [ division_field(%w[d1 Product]), Hris::Field.new(id: "work.department", name: "Team", kind: :text) ]
      mirror(@staff[0] => { division: "d1", team_label: "Payments" })
      mirror(@staff[0] => { division: "d1", team: :unreadable })

      assert OrgUnit.live.exists?(external_ref: "work.department/Payments")
    end

    should "keep every text unit when the HRIS sends nobody" do
      @catalogue = [ division_field(%w[d1 Product]), Hris::Field.new(id: "work.department", name: "Team", kind: :text) ]
      mirror(@staff[0] => { division: "d1", team_label: "Payments" })
      mirror({})

      assert OrgUnit.live.exists?(external_ref: "work.department/Payments")
    end

    should "keep a text unit nobody is seen holding while a record withholds the field" do
      @catalogue = [ division_field(%w[d1 Product]), Hris::Field.new(id: "work.department", name: "Team", kind: :text) ]
      mirror(@staff[0] => { division: "d1", team_label: "Payments" })
      mirror(@staff[0] => { division: "d1" })

      assert OrgUnit.live.exists?(external_ref: "work.department/Payments")
    end
  end

  context "memberships" do
    setup do
      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d1", team: "t1" })
    end

    should "move a person whose value changes, end one sent blank, and keep one withheld" do
      result = mirror(@staff[0] => { division: "d1", team: "t2" }, @staff[1] => { division: "d1", team: :blank })

      assert_equal unit("work.department/t2").id, team_membership(@staff[0])&.unit_id
      assert_nil team_membership(@staff[1])
      assert_empty result[:errors]

      mirror(@staff[0] => { division: "d1" })
      assert_equal unit("work.department/t2").id, team_membership(@staff[0])&.unit_id
    end

    should "change nothing for a person whose value can't be read" do
      result = mirror(@staff[0] => { division: "d1", team: :unreadable }, @staff[1] => { division: "d1", team: :unreadable })

      assert_equal unit("work.department/t1").id, team_membership(@staff[0])&.unit_id
      assert_equal unit("work.department/t1").id, team_membership(@staff[1])&.unit_id
      assert_empty result[:errors]
    end

    should "leave a hand-added person's Espalia membership alone" do
      hand_added = create(:person, tenant: @tenant)
      @people.record_person(hand_added.id, provider: "espalia", effective_on: "2026-11-01", employment_status: "employed")
      @people.set_membership(hand_added.id, unit("work.department/t1").id, provider: "espalia", effective_on: "2026-11-01")

      mirror(@staff[0] => { division: "d1", team: "t1" })

      assert_equal "espalia", OrgMembership.find_by!(person_id: hand_added.id).provider
    end

    should "not give a second membership to someone Espalia placed, once the HRIS starts sending them" do
      hand_added = create(:person, tenant: @tenant)
      @people.record_person(hand_added.id, provider: "espalia", effective_on: "2026-11-01", employment_status: "employed")
      @people.set_membership(hand_added.id, unit("work.department/t1").id, provider: "espalia", effective_on: "2026-11-01")
      hand_added.update!(hris_source: "hibob", external_id: "hb-late")

      mirror(hand_added => { division: "d1", team: "t2" })

      assert_equal [ "espalia" ], OrgMembership.where(person_id: hand_added.id, unit_id: OrgUnit.where(level_id: @team)).pluck(:provider)
    end

    should "write each person's change as its own cause, by SYSTEM, from the HRIS, dated today" do
      mirror(@staff[0] => { division: "d1", team: "t2" }, @staff[1] => { division: "d1", team: "t2" })

      events = [ @staff[0], @staff[1] ].map { |person| person_events(person).last }
      assert_equal [ OrgGraph::Events::MembershipMoved ] * 2, events.map(&:class)
      assert_equal 2, events.map { it.metadata[:correlation_id] }.uniq.size
      assert(events.all? { it.data[:effective_on] == TODAY.iso8601 })
    end
  end

  context "parents" do
    should "list a unit whose people sit under different units above, and keep its parent" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      result = mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2", team: "t1" })

      assert_equal [ "Payments" ], result[:split_units].map { it[:name] }
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "list a new unit whose people disagree, and create it with no parent" do
      result = mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2", team: "t1" })

      assert_equal [ "Payments" ], result[:split_units].map { it[:name] }
      assert_nil unit("work.department/t1").parent_id
    end

    should "never seat a new unit inside a unit's own structure, listing it with the structure instead" do
      mirror(@staff[0] => { division: "d1" })
      product = unit("work.division/d1")
      declare_lane(product.id)

      result = mirror(@staff[0] => { division: "d1", team: "t1" })

      payments = unit("work.department/t1")
      assert_nil payments.parent_id
      assert_equal [ { unit_id: payments.id, name: "Payments", parent_id: product.id, structure_unit_id: product.id } ],
                   result[:units_in_structures]
      assert_empty result[:errors]
    end

    should "list nothing for a new unit inside a structure that fails to be written" do
      mirror(@staff[0] => { division: "d1" })
      product = unit("work.division/d1")
      declare_lane(product.id)
      handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      attempted = []
      handler.define_singleton_method(:create_unit) { |unit_id, *, **| attempted << unit_id && raise("Unit name is taken") }

      result = nil
      reports = capture_error_reports(RuntimeError) do
        result = OrgGraph::StructureCommandHandler.stub(:new, handler) { mirror(@staff[0] => { division: "d1", team: "t1" }) }
      end

      assert_equal [ "Unit name is taken" ], result[:errors].pluck(:error)
      assert_equal [ [ true, { tenant_id: @tenant.id, unit_id: attempted.sole } ] ], reports.map { [ it.handled, it.context ] }
      assert_empty result[:units_in_structures]
      assert_not HrisSyncIssue.exists?
    end

    should "keep an existing unit's parent when its people move inside a unit's own structure" do
      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2" })
      platform = unit("work.division/d2")
      declare_lane(platform.id)

      results = Array.new(2) { mirror(@staff[0] => { division: "d2", team: "t1" }, @staff[1] => { division: "d2" }) }

      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
      assert_equal [ [ "Payments", platform.id ] ] * 2, results.map { it[:units_in_structures].map { |row| row.values_at(:name, :structure_unit_id) }.sole }
      assert_not HrisUnitParentProposal.exists?
    end

    should "keep a unit left out of a structure as a sync issue until the HRIS moves it back" do
      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2" })
      platform = unit("work.division/d2")
      declare_lane(platform.id)
      readings = { @staff[0] => { division: "d2", team: "t1" }, @staff[1] => { division: "d2" } }

      mirror(readings)
      mirror_with(readings, today: TODAY + 1)

      issue = HrisSyncIssue.sole
      assert_equal [ "in_structure", "hibob", unit("work.department/t1").id, platform.id, platform.id, TODAY, TODAY + 1 ],
                   issue.values_at(:kind, :provider, :unit_id, :parent_id, :structure_unit_id, :first_seen_on, :last_seen_on)

      mirror_with({ @staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2" } }, today: TODAY + 2)

      assert_not HrisSyncIssue.exists?
    end

    should "start over when a sync between two readings reads no parent" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" })
      mirror(@staff[0] => { team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" })

      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "start over when a sync between two readings reads nobody in the unit" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" })
      mirror(@staff[0] => { division: "d2" })
      mirror(@staff[0] => { division: "d2", team: "t1" })

      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "start over when a sync between two readings skips the unit's level" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" })
      catalogue = @catalogue
      @catalogue = [ catalogue[0] ]
      mirror(@staff[0] => { division: "d2", team: "t1" })
      @catalogue = catalogue
      mirror(@staff[0] => { division: "d2", team: "t1" })

      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end

    should "move a unit only once two syncs in a row read the same new parent" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      platform = { division: "d2", team: "t1" }

      mirror(@staff[0] => platform)
      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id

      mirror(@staff[0] => platform)
      assert_equal unit("work.division/d2").id, unit("work.department/t1").parent_id
      assert_not HrisUnitParentProposal.exists?
    end

    should "drop a proposed parent when its people next disagree" do
      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" }, @staff[1] => { division: "d2", team: "t1" })
      assert HrisUnitParentProposal.exists?

      mirror(@staff[0] => { division: "d1", team: "t1" }, @staff[1] => { division: "d2", team: "t1" })

      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
      assert_not HrisUnitParentProposal.exists?
    end

    should "drop a proposed parent when the next sync reads the parent it has" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" })
      assert HrisUnitParentProposal.exists?

      mirror(@staff[0] => { division: "d1", team: "t1" })

      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
      assert_not HrisUnitParentProposal.exists?
    end

    should "leave no proposed parent behind a retiring unit" do
      @catalogue[0] = division_field(%w[d1 Product], %w[d2 Platform], %w[d3 Data])
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" })
      @catalogue[1] = team_field(%w[t2 Search])

      mirror(@staff[0] => { division: "d3", team: "t1" })

      assert_not OrgUnit.live.exists?(external_ref: "work.department/t1")
      assert_not HrisUnitParentProposal.exists?
    end

    should "read the parent from the type its kind states, not from the level above" do
      @structure.set_kind_parents(@team, parent_ids: [], top: true, effective_on: "2026-01-01")
      mirror(@staff[0] => { division: "d1", team: "t1" })

      assert_nil unit("work.department/t1").parent_id
    end

    should "keep the parent of a unit nobody reads a value for" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { team: "t1" })
      mirror(@staff[0] => { team: "t1" })

      assert_equal unit("work.division/d1").id, unit("work.department/t1").parent_id
    end
  end

  context "brakes" do
    should "end no membership when more would end than the brake allows" do
      crowd = Array.new(8) { |index| recorded_person("hb-crowd-#{index}") }
      mirror(crowd.to_h { [ it, { division: "d1", team: "t1" } ] })

      result = mirror(crowd.to_h { [ it, { division: "d1", team: :blank } ] })

      assert(crowd.all? { team_membership(it) })
      assert_match(/memberships would end/, result[:errors].sole[:error])
    end

    should "end every membership under one cause when a handover lifts the brake" do
      crowd = Array.new(8) { |index| recorded_person("hb-crowd-#{index}") }
      mirror(crowd.to_h { [ it, { division: "d1", team: "t1" } ] })
      cause_id = SecureRandom.uuid_v7

      result = mirror_with(crowd.to_h { [ it, { division: "d1", team: :blank } ] }, cause_id:, brake: false)

      assert_empty result[:errors]
      assert(crowd.none? { team_membership(it) })
      assert_equal [ cause_id ], crowd.map { person_events(it).last.metadata[:correlation_id] }.uniq
    end

    should "retire no unit whose retirement would end more memberships than the brake allows" do
      crowd = Array.new(8) { |index| recorded_person("hb-crowd-#{index}") }
      mirror(crowd.to_h { [ it, { division: "d1", team: "t1" } ] })
      @catalogue[1] = team_field(%w[t2 Search])

      result = mirror(crowd.to_h { [ it, { division: "d1", team: "t1" } ] })

      assert OrgUnit.live.exists?(external_ref: "work.department/t1")
      assert(crowd.all? { team_membership(it) })
      assert_match(/8 of 16 memberships would end/, result[:errors].sole[:error])
    end

    should "count a retiring unit's members against the brake when they move at another level" do
      crowd = Array.new(8) { |index| recorded_person("hb-crowd-#{index}") }
      mirror(crowd.to_h { [ it, { division: "d1", team: "t1" } ] })
      @catalogue[1] = team_field(%w[t2 Search])

      result = mirror(crowd.to_h { [ it, { division: "d2", team: "t1" } ] })

      assert OrgUnit.live.exists?(external_ref: "work.department/t1")
      assert(crowd.all? { team_membership(it) })
      assert_match(/8 of 16 memberships would end/, result[:errors].sole[:error])
    end

    should "count a retiring unit's members whose move out of it failed" do
      crowd = Array.new(8) { |index| recorded_person("hb-crowd-#{index}") }
      mirror(crowd.to_h { [ it, { division: "d1", team: "t1" } ] })
      @catalogue[1] = team_field(%w[t2 Search])

      build = OrgGraph::CommandHandler.method(:new)
      refusing = ->(**options) { build.call(**options).tap { it.define_singleton_method(:move_membership) { |*| raise "refused" } } }
      result = nil
      reports = capture_error_reports(RuntimeError) do
        result = OrgGraph::CommandHandler.stub(:new, refusing) { mirror(crowd.to_h { [ it, { division: "d1", team: "t2" } ] }) }
      end

      assert_equal crowd.map { { tenant_id: @tenant.id, person_id: it.id } }.to_set, reports.to_set(&:context)
      assert OrgUnit.live.exists?(external_ref: "work.department/t1")
      assert(crowd.all? { team_membership(it) })
      assert_match(/8 of 16 memberships would end/, result[:errors].last[:error])
    end

    should "log a member's failed move by class, location and id, without the dates it quotes" do
      member = recorded_person("hb-mover")
      mirror({ member => { division: "d1", team: "t1" } })
      @catalogue[1] = team_field(%w[t2 Search])

      build = OrgGraph::CommandHandler.method(:new)
      refusing = ->(**options) { build.call(**options).tap { it.define_singleton_method(:move_membership) { |*| raise "A membership can't move before its last change on 2031-02-28" } } }
      lines = error_report_lines { OrgGraph::CommandHandler.stub(:new, refusing) { mirror({ member => { division: "d1", team: "t2" } }) } }

      assert_match(/class=RuntimeError location=\S+ severity=warning handled=true tenant_id=#{@tenant.id} person_id=#{member.id}$/, lines.sole)
      assert_no_match(/message=|2031/, lines.sole)
    end

    should "count a membership once when it is both blanked and in a retiring unit" do
      mirror(@staff.to_h { [ it, { division: "d1", team: "t1" } ] })
      @catalogue[1] = team_field(%w[t2 Search])

      result = mirror(@staff.to_h { [ it, { division: "d1", team: :blank } ] })

      assert_empty result[:errors]
      assert_not OrgUnit.live.exists?(external_ref: "work.department/t1")
      assert(@staff.none? { team_membership(it) })
    end

    should "retire no unit when more would retire than the brake allows" do
      @catalogue[1] = team_field(*Array.new(8) { |index| [ "t#{index}", "Team #{index}" ] })
      people = Array.new(8) { |index| recorded_person("hb-team-#{index}") }
      mirror(people.each_with_index.to_h { |person, index| [ person, { division: "d1", team: "t#{index}" } ] })
      @catalogue[1] = team_field(%w[t99 Other])
      result = mirror(people.to_h { [ it, { division: "d1", team: "t99" } ] })

      assert_equal 8, OrgUnit.live.where(level_id: @team).where.not(external_ref: "work.department/t99").count
      assert_match(/mirrored units would retire/, result[:errors].sole[:error])
    end
  end

  should "skip a list level whose items the HRIS didn't send, retiring nothing" do
    mirror(@staff[0] => { division: "d1", team: "t1" })
    @catalogue[1] = team_field
    result = mirror(@staff[0] => { division: "d1", team: "t1" })

    assert OrgUnit.live.exists?(external_ref: "work.department/t1")
    assert_match(/sent no items for Department/, result[:errors].sole[:error])
  end

  should "skip a level whose field the HRIS no longer has, and say so" do
    @catalogue = [ division_field(%w[d1 Product]) ]
    result = mirror(@staff[0] => { division: "d1", team: "t1" })

    assert OrgUnit.exists?(external_ref: "work.division/d1")
    assert_not OrgUnit.exists?(level_id: @team)
    assert_match(/no field work.department/, result[:errors].sole[:error])
  end

  context "with the clock moving before each write" do
    setup do
      tick = -> { travel 2.seconds }
      @hook = Module.new do
        define_method(:with_person) { |*args, **kwargs, &block| tick.call.then { super(*args, **kwargs, &block) } }
        define_method(:with_structure) { |*args, **kwargs, &block| tick.call.then { super(*args, **kwargs, &block) } }
      end
      OrgGraph::Repository.prepend(@hook)
    end

    teardown do
      @hook.send(:define_method, :with_person) { |*args, **kwargs, &block| super(*args, **kwargs, &block) }
      @hook.send(:define_method, :with_structure) { |*args, **kwargs, &block| super(*args, **kwargs, &block) }
    end

    should "learn the people one unit gains at one moment" do
      before = last_event_id
      mirror(@staff.to_h { [ it, { division: "d1", team: "t1" } ] })

      joined = written_since(before).select { it.is_a?(OrgGraph::Events::MembershipSet) }.group_by { it.data[:unit_id] }
      assert_equal [ unit("work.division/d1").id, unit("work.department/t1").id ].sort, joined.keys.sort
      joined.each_value do |events|
        assert_equal 3, events.size
        assert_equal 1, events.map(&:timestamp).uniq.size
      end
    end

    should "learn a unit's rename and its move at one moment" do
      mirror(@staff[0] => { division: "d1", team: "t1" })
      mirror(@staff[0] => { division: "d2", team: "t1" })
      @catalogue[1] = team_field(%w[t1 Billing], %w[t2 Search])
      before = last_event_id
      mirror(@staff[0] => { division: "d2", team: "t1" })

      team = unit("work.department/t1")
      changed = written_since(before).select { it.data[:unit_id] == team.id }
      assert_equal [ OrgGraph::Events::UnitMoved, OrgGraph::Events::UnitRenamed ], changed.map(&:class).sort_by(&:name)
      assert_equal 1, changed.map(&:timestamp).uniq.size
      assert_equal [ "Billing", unit("work.division/d2").id ], [ team.name, team.parent_id ]
    end
  end

  should "write the rest of a unit's people when one of them fails" do
    refused = @staff[0].id
    original = OrgGraph::CommandHandler.instance_method(:set_membership)
    OrgGraph::CommandHandler.define_method(:set_membership) do |person_id, *args, **kwargs|
      raise ArgumentError, "refused" if person_id == refused

      original.bind_call(self, person_id, *args, **kwargs)
    end

    result = mirror(@staff.to_h { [ it, { division: "d1", team: "t1" } ] })

    assert_nil team_membership(@staff[0])
    assert_equal [ unit("work.department/t1").id ] * 2, @staff.drop(1).map { team_membership(it).unit_id }
    assert_equal [ refused ] * 2, result[:errors].pluck(:person_id)
  ensure
    OrgGraph::CommandHandler.define_method(:set_membership, original) if original
  end

  should "undo a group whose transaction fails, and go on with the rest" do
    groups = 0
    original = OrgGraph::StructureCommandHandler.instance_method(:at_one_moment)
    OrgGraph::StructureCommandHandler.define_method(:at_one_moment) do |&block|
      raise ActiveRecord::LockWaitTimeout, "lock timed out" if (groups += 1) == 2

      original.bind_call(self, &block)
    end

    result = nil
    reported = assert_error_reported(ActiveRecord::LockWaitTimeout) { result = mirror(@staff.to_h { [ it, { division: "d1", team: "t1" } ] }) }

    assert_not_includes reported.context.values, "work.department/t1"
    assert unit("work.division/d1")
    assert_nil OrgUnit.find_by(external_ref: "work.department/t1")
    assert_equal [ { unit: "work.department/t1", error: "lock timed out" } ], result[:errors]
    assert_equal 4, result[:org_graph_events]
    assert_equal [ unit("work.division/d1").id ] * 3, @staff.map { OrgMembership.find_by(person_id: it.id).unit_id }
  ensure
    OrgGraph::StructureCommandHandler.define_method(:at_one_moment, original) if original
  end

  private

  def last_event_id = Rails.configuration.event_store.read.backward.limit(1).first.event_id

  def written_since(event_id) = Rails.configuration.event_store.read.from(event_id).to_a

  def declare_lane(unit_id)
    admin = create(:tenant_user, tenant: @tenant, role: :admin)
    OrgGraph::StructureCommandHandler.new(actor: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil))
                                     .declare_structure(unit_id, levels: [ { level_id: SecureRandom.uuid_v7, name: "Lane" } ], conversion: {},
                                                                 effective_on: TODAY)
  end

  def mirror(readings) = mirror_with(readings)

  # Leaves t1 under Product with a proposal to move it under Platform, and
  # adds a third division for a later run to read.
  def proposing_platform
    @catalogue = [ division_field(%w[d1 Product], %w[d2 Platform], %w[d3 Data]), team_field(%w[t1 Payments], %w[t2 Search]) ]
    mirror(@staff[0] => { division: "d1", team: "t1" })
    mirror(@staff[0] => { division: "d2", team: "t1" })
    assert HrisUnitParentProposal.sole
  end

  # Runs the block before the mirror's first write, then writes as usual.
  def once(&before)
    done = false
    lambda do |**_options, &write|
      before.call unless done
      done = true
      write.call
    end
  end

  # Runs the block as the run's nth unit group begins, after it has read the
  # group's level and units.
  def before_group(number, &before)
    groups = 0
    lambda do |**options, &write|
      before.call if options[:skipped_as] == :mirror_groups && (groups += 1) == number
      write.call
    end
  end

  def hand_back_team
    @structure.hand_back_level(@team, effective_on: TODAY)
    Hris::LevelMirror.forget_parent_readings([ OrgTaxonomyLevel.find(@team) ])
  end

  # Saves another account before the mirror's first write, by the block given
  # or by writing the credentials straight to the row.
  def changing_account(&save)
    save ||= -> { Tenant.where(id: @tenant.id).update_all(hris_credentials: { "service_user_id" => "another-service-user" }) }
    adapter = Hris::Hibob::Adapter.new(Tenant.find(@tenant.id))
    lambda do |**options, &write|
      save.()
      adapter.send(:writing_as_began, **options, &write)
    end
  end

  def mirror_with(readings, **options)
    result = { errors: [], split_units: [], units_in_structures: [], org_graph_events: 0 }
    Hris::LevelMirror.new(provider: "hibob", catalogue: @catalogue, readings: readings.to_h { |person, held| [ person, reading(held) ] },
                          result:, **options.reverse_merge(today: TODAY)).call
    result
  end

  def reading(held)
    values = {}
    values["work.division"] = Hris::FieldValue.new(state: :value, id: held[:division], label: held[:division]) if held[:division]
    case held[:team]
    when :blank then values["work.department"] = Hris::FieldValue.blank
    when :unreadable then values["work.department"] = Hris::FieldValue.unreadable
    when String then values["work.department"] = Hris::FieldValue.new(state: :value, id: held[:team], label: held[:team])
    end
    values["work.department"] = Hris::FieldValue.new(state: :value, label: held[:team_label]) if held[:team_label]
    Reading.new(values)
  end

  def division_field(*items) = list_field("work.division", "Division", items)

  def team_field(*items) = list_field("work.department", "Department", items)

  def list_field(id, name, items)
    Hris::Field.new(id:, name:, kind: :list, values: items.map { |item_id, label| Hris::Field::Value.new(id: item_id, name: label) })
  end

  def recorded_person(external_id)
    person = create(:person, tenant: @tenant, hris_source: "hibob", external_id:)
    @people.record_person(person.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
    person
  end

  def unit(ref) = OrgUnit.live.find_by!(external_ref: ref)

  def team_membership(person)
    OrgMembership.in_live_units.find_by(person_id: person.id, unit_id: OrgUnit.where(level_id: @team))
  end

  def person_events(person)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).to_a
  end
end
