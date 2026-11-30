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

  def changes(unit = :payments, **window) = tenant { OrgGraph::ReportingLineChanges.new(unit: OrgUnit.find(@org[unit]), **window).to_a }

  def reached(unit = :payments) = changes(unit).map { [ name_of(it.person_id), name_of(it.owner_id), it.effective_on.iso8601 ] }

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
    assert_equal [ first.id, first.learned_at ], [ found.first.id, found.first.learned_at ]
    assert_operator found.last.learned_at, :>, first.learned_at
    assert_empty changes(after: first.learned_at, through: found.last.learned_at - 1.second)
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
    manage(:ezra, :brook, "2026-01-05")
    manage(:ezra, :ada, "2026-03-01")

    assert_equal [ [ "Ezra Pell", "Brook Tamsin", "2026-03-01" ] ], reached
  end

  should "read only the changes learned in the window" do
    manage(:brook, :ada, "2026-03-01")
    learned = changes.first.learned_at

    assert_empty changes(after: learned)
    assert_empty changes(through: learned - 1.second)
    assert_equal 1, changes(after: learned - 1.second, through: learned).size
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

    found = tenant { assert_queries_count(1) { OrgGraph::ReportingLineChanges.new(unit:).to_a } }

    assert_equal [ @org[:brook].id ], found.map(&:person_id)
  end
end
