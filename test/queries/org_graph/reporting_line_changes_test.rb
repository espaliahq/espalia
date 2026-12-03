# frozen_string_literal: true

require "test_helper"

class OrgGraph::ReportingLineChangesTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    # Brook owns Checkout, above Payments, and reports to Ezra.
    own(:checkout, :brook, "2026-01-05")
    manage(:brook, :ezra, "2026-01-05")
  end

  def own(unit, person, on) = tenant { @structure.add_unit_owner(@org[unit], @org[person].id, effective_on: on) }

  def disown(unit, person, on) = tenant { @structure.remove_unit_owner(@org[unit], @org[person].id, effective_on: on) }

  def manage(person, manager, on)
    tenant { @handler.apply_facts(@org[person].id, provider: "espalia", effective_on: on, manager_id: manager && @org[manager].id) }
  end

  def tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def changes(unit = :payments, limit: 100) = tenant { OrgGraph::ReportingLineChanges.new(unit: OrgUnit.find(@org[unit]), limit:).to_a }

  def reached(unit = :payments)
    changes(unit).flat_map { |change| change.owner_ids.map { [ name_of(change.person_id), name_of(it), change.effective_on.iso8601 ] } }
  end

  def name_of(id) = tenant { Person.find(id).name }

  should "find an owner's own manager change, on the unit and the units below it" do
    manage(:brook, :ada, "2026-03-01")

    assert_equal [ [ "Brook Tamsin", "Brook Tamsin", "2026-03-01" ] ], reached(:payments)
    assert_equal [ [ "Brook Tamsin", "Brook Tamsin", "2026-03-01" ] ], reached(:checkout)
    assert_empty reached(:platform)
  end

  should "keep a change at the moment it was first learned when a later one ends it" do
    manage(:brook, :ada, "2026-03-01")
    first = changes.sole
    travel 1.hour
    manage(:brook, :cyril, "2026-05-01")

    found = changes.sort_by(&:effective_on)
    assert_equal [ "2026-03-01", "2026-05-01" ], found.map { it.effective_on.iso8601 }
    assert_equal [ first.event_id, first.learned_at ], [ found.first.event_id, found.first.learned_at ]
    assert_operator found.last.learned_at, :>, first.learned_at
  end

  should "keep a change at the moment, and from the provider, that first recorded it when another restates it" do
    manage(:brook, :ada, "2026-03-01")
    first = changes.sole
    travel 1.hour
    tenant do
      @org[:brook].update_columns(external_id: "hibob-brook", hris_source: "hibob")
      @structure.set_fact_provider("manager", "hibob", effective_on: "2026-03-01")
      @handler.apply_facts(@org[:brook].id, provider: "hibob", effective_on: "2026-03-01", manager_id: @org[:ada].id)
    end

    restated = changes.sole
    assert_equal [ first.event_id, first.learned_at, "espalia" ], [ restated.event_id, restated.learned_at, restated.provider ]
  end

  should "not count the same manager from another provider as a change" do
    tenant do
      @org[:brook].update_columns(external_id: "hibob-brook", hris_source: "hibob")
      @structure.set_fact_provider("manager", "hibob", effective_on: "2026-03-01")
    end
    tenant { @handler.apply_facts(@org[:brook].id, provider: "hibob", effective_on: "2026-03-01", manager_id: @org[:ezra].id) }

    assert_empty reached
  end

  should "find a change above an owner, and say whose line it reached" do
    manage(:ezra, :dot, "2026-02-01")
    manage(:ezra, :ada, "2026-03-01")

    assert_equal [ [ "Ezra Pell", "Brook Tamsin", "2026-03-01" ] ], reached
  end

  should "not count a person's first recorded manager as a change" do
    manage(:ezra, :ada, "2026-03-01")

    assert_empty reached
  end

  should "not count a person's first named manager as a change after a period recorded with none" do
    tenant do
      @org[:ezra].update_columns(external_id: "hibob-ezra", hris_source: "hibob")
      @structure.set_fact_provider("manager", "hibob", effective_on: "2026-02-01")
      @handler.apply_facts(@org[:ezra].id, provider: "hibob", effective_on: "2026-02-01", manager_id: nil)
      assert OrgFactPeriod.where(subject_id: @org[:ezra].id, fact: "manager", superseded_at: nil, effective_from: "2026-02-01")
                          .where("value ->> 'manager_id' IS NULL").exists?
      @handler.apply_facts(@org[:ezra].id, provider: "hibob", effective_on: "2026-03-01", manager_id: @org[:ada].id)
    end

    assert_empty reached
  end

  should "count a manager removed, and one recorded after the period with none" do
    manage(:brook, nil, "2026-02-01")
    manage(:brook, :ada, "2026-03-01")

    assert_equal [ [ "Brook Tamsin", "Brook Tamsin", "2026-02-01" ], [ "Brook Tamsin", "Brook Tamsin", "2026-03-01" ] ],
                 reached.sort_by(&:last)
  end

  should "give no entry for an owner appointed after their manager changed" do
    manage(:dot, :ezra, "2026-01-05")
    manage(:dot, :ada, "2026-03-01")
    own(:payments, :dot, "2026-04-01")

    assert_empty reached
  end

  should "give no entry for a former owner's later manager change" do
    disown(:checkout, :brook, "2026-02-01")
    manage(:brook, :ada, "2026-03-01")

    assert_empty reached
  end

  should "keep the entry for someone above the owner then, though not now" do
    manage(:ezra, :dot, "2026-01-05")
    manage(:ezra, :ada, "2026-03-01")
    manage(:brook, :cyril, "2026-04-01")

    assert_equal [ [ "Brook Tamsin", "Brook Tamsin", "2026-04-01" ], [ "Ezra Pell", "Brook Tamsin", "2026-03-01" ] ],
      reached.sort_by(&:last).reverse
  end

  should "give no entry for a change below the owner" do
    manage(:cyril, :brook, "2026-01-05")
    manage(:cyril, :ada, "2026-03-01")

    assert_empty reached
  end

  should "give no entry once the owner has left" do
    tenant { @handler.leave(@org[:brook].id, provider: "espalia", effective_on: "2026-02-01") }
    manage(:ezra, :dot, "2026-01-05")
    manage(:ezra, :ada, "2026-03-01")

    assert_empty reached
  end

  should "stop at a cycle in the reporting lines" do
    own(:payments, :dot, "2026-01-05")
    manage(:dot, :cyril, "2026-01-05")
    manage(:cyril, :dot, "2026-01-05")
    manage(:ezra, :dot, "2026-01-05")
    manage(:ezra, :ada, "2026-03-01")

    assert_equal [ [ "Ezra Pell", "Brook Tamsin", "2026-03-01" ] ], reached
  end

  should "read the newest changes down to the limit, newest learned first" do
    manage(:brook, :ada, "2026-03-01")
    travel 1.hour
    manage(:brook, :dot, "2026-06-01")
    travel 1.hour
    manage(:brook, :cyril, "2026-05-01")

    assert_equal %w[2026-05-01 2026-06-01 2026-03-01], changes.map { it.effective_on.iso8601 }
    assert_equal %w[2026-05-01 2026-06-01], changes(limit: 2).map { it.effective_on.iso8601 }
  end

  should "order changes learned together by date, then by event" do
    manage(:dot, :ezra, "2026-01-05")
    own(:payments, :dot, "2026-01-05")
    travel 1.hour
    freeze_time
    manage(:brook, :ada, "2026-03-01")
    manage(:brook, :cyril, "2026-05-01")
    manage(:dot, :ada, "2026-05-01")

    found = changes
    assert_equal [ "2026-05-01", "2026-05-01", "2026-03-01" ], found.map { it.effective_on.iso8601 }
    assert_equal found.first(2).map(&:event_id).sort, found.first(2).map(&:event_id)
  end

  should "read many irrelevant manager changes in one statement" do
    others = tenant { Array.new(40) { create(:person, tenant: @tenant) } }
    tenant do
      others.each do |person|
        @handler.record_person(person.id, **PROVENANCE, employment_status: "employed", manager_id: @org[:ada].id)
        @handler.apply_facts(person.id, provider: "espalia", effective_on: "2026-03-01", manager_id: @org[:cyril].id)
      end
    end
    manage(:brook, :ada, "2026-03-01")
    unit = tenant { OrgUnit.find(@org[:payments]) }

    found = tenant { assert_queries_count(1) { OrgGraph::ReportingLineChanges.new(unit:, limit: 26).to_a } }

    assert_equal [ @org[:brook].id ], found.map(&:person_id)
  end

  should "walk a day once a statement, however many changes took effect on it" do
    owners = tenant { Array.new(30) { create(:person, tenant: @tenant) } }
    tenant do
      owners.each do |person|
        @handler.record_person(person.id, **PROVENANCE, employment_status: "employed", manager_id: @org[:ezra].id)
        @structure.add_unit_owner(@org[:payments], person.id, effective_on: "2026-01-05")
        @handler.apply_facts(person.id, provider: "espalia", effective_on: "2026-03-01", manager_id: @org[:ada].id)
      end
    end
    unit = tenant { OrgUnit.find(@org[:payments]) }

    newest, every = ActiveRecord::Base.uncached do
      tenant do
        [ assert_queries_count(1) { OrgGraph::ReportingLineChanges.new(unit:, limit: 26).to_a },
          assert_queries_count(2) { OrgGraph::ReportingLineChanges.new(unit:, limit: 26).each.to_a } ]
      end
    end

    assert_equal 26, newest.size
    assert_equal owners.map(&:id).sort, every.map(&:person_id).sort
  end

  should "read the next candidates only for a reader who reads past the first, about limit rows a statement" do
    manage_many(:brook, 7)
    unit = tenant { OrgUnit.find(@org[:payments]) }
    rows = []
    count = ->(event) { rows << event.payload[:row_count] if event.payload[:sql].include?("first_learned") }

    newest, every = ActiveRecord::Base.uncached do
      ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
        tenant { [ OrgGraph::ReportingLineChanges.new(unit:, limit: 3).to_a, OrgGraph::ReportingLineChanges.new(unit:, limit: 3).each.to_a ] }
      end
    end

    assert_equal [ 3, 3, 3, 1 ], rows, "one statement for the newest three, then three for all seven"
    assert_equal every.first(3), newest
    assert_equal 7, every.size
  end

  should "read the same changes a statement at a time as in one" do
    manage(:ezra, :dot, "2026-02-01")
    manage(:dot, :faye, "2026-01-05")
    own(:payments, :dot, "2026-01-05")
    manage_many(:brook, 4)
    freeze_time
    manage(:ezra, :ada, "2026-03-01")
    manage(:dot, :cyril, "2026-03-01")
    manage(:cyril, :ada, "2026-03-01")
    disown(:payments, :dot, "2026-04-01")
    manage(:dot, :ezra, "2026-05-01")

    whole = changes(limit: 100)
    assert_operator whole.size, :>, 4
    [ 1, 2, 3 ].each { |limit| assert_equal whole, read_all(limit:), "#{limit} a statement" }
  end

  should "neither repeat nor skip a candidate when a manager change is learned between two statements" do
    manage_many(:brook, 4)
    before = changes
    unit = tenant { OrgUnit.find(@org[:payments]) }
    calls = 0
    late = lambda do
      calls += 1
      next unless calls == 2

      travel 1.hour
      manage(:brook, :ezra, "2026-12-01")
    end

    found = ActiveRecord::Base.uncached { tenant { OrgGraph::ReportingLineChanges.new(unit:, limit: 2, before_statement: late).each.to_a } }

    assert_equal before, found
    assert_equal [ "2026-12-01", *before.map { it.effective_on.iso8601 } ], changes.map { it.effective_on.iso8601 },
                 "the late change counts on the next read"
  end

  should "finish a deep read where most candidates reach no owner" do
    manage(:brook, :ada, "2026-01-20")
    disown(:checkout, :brook, "2026-02-01")
    travel 1.hour
    manage_many(:brook, 30, from: Date.new(2026, 3, 1))
    calls = 0

    found = tenant { OrgGraph::ReportingLineChanges.new(unit: OrgUnit.find(@org[:payments]), limit: 4, before_statement: -> { calls += 1 }).to_a }

    assert_equal [ "2026-01-20" ], found.map { it.effective_on.iso8601 }
    assert_equal 8, calls, "31 candidates, four a statement"
  end

  should "call before_statement before each statement it runs" do
    manage_many(:brook, 4)
    unit = tenant { OrgUnit.find(@org[:payments]) }
    calls = 0

    ActiveRecord::Base.uncached do
      tenant { OrgGraph::ReportingLineChanges.new(unit:, limit: 2, before_statement: -> { calls += 1 }).each.to_a }
    end

    assert_equal 3, calls, "two full statements, then one that finds nothing left"
  end

  # A new manager for the person every day from `from`, each learned an hour after the one before.
  def manage_many(person, count, from: Date.new(2026, 3, 1))
    managers = %i[ada cyril dot faye].reject { it == person }
    count.times do |i|
      manage(person, managers[i % managers.size], (from + i).iso8601)
      travel 1.hour
    end
  end

  def read_all(limit:) = tenant { OrgGraph::ReportingLineChanges.new(unit: OrgUnit.find(@org[:payments]), limit:).each.to_a }
end
