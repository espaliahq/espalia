# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class Hris::LevelHandoverTest < ActiveSupport::TestCase
  include RebuildLock

  FakeAdapter = Struct.new(:values, :fields) do
    def provider_name = "hibob"
    include Hris::SelectableField

    def catalogue_id(field_id) = field_id
    def field_catalogue = fields
    def read_field(_field_id, kind:, alongside: nil) = values
  end

  TODAY = Date.new(2026, 11, 13)
  TEAM = Hris::Field.new(id: "work.team", name: "Team", kind: :list, category: "work", field_type: "list",
                         values: [ %w[7 Payments], %w[8 Search], %w[9 Growth] ].map { |id, name| Hris::Field::Value.new(id:, name:) })

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @actor = OrgGraph::Authorization::SYSTEM
    @structure = OrgGraph::StructureCommandHandler.new(actor: @actor)
    @people = OrgGraph::CommandHandler.new(actor: @actor)
    @level_id = SecureRandom.uuid_v7
    @structure.claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
    @structure.define_taxonomy([ { level_id: @level_id, name: "Team" } ], effective_on: "2026-01-01")
    @payments, @search, @legacy = %w[Payments Search Legacy].map do |name|
      SecureRandom.uuid_v7.tap { @structure.create_unit(it, name, level_id: @level_id, effective_on: "2026-01-01") }
    end
    @staff = Array.new(4) { |index| recorded_person("hb-#{index}") }
    @hand_added = recorded_person("hb-hand")
    @joiner = recorded_person("hb-joiner")
    [ [ @staff[0], @payments ], [ @staff[1], @payments ], [ @staff[2], @search ], [ @staff[3], @legacy ],
      [ @hand_added, @payments ] ].each { |person, unit| join(person, unit) }
    @values = { "hb-0" => item("7", "Payments"), "hb-1" => item("8", "Search"), "hb-2" => item("8", "Search"),
                "hb-3" => Hris::FieldValue.blank, "hb-joiner" => item("7", "Payments") }
    @matches = { @payments => "7", @search => "8" }
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  context "#compare" do
    should "suggest a value for each unit by name, and match none" do
      units = compare.units.index_by { it[:name] }

      assert_equal({ key: "7", label: "Payments" }, units["Payments"][:suggestion])
      assert_nil units["Legacy"][:suggestion]
      assert_equal [ "Legacy", "Payments", "Search" ], compare.unresolved.sort
    end

    should "count each unit's members by the value they hold" do
      payments = compare.units.find { it[:name] == "Payments" }

      assert_equal 3, payments[:members]
      assert_equal [ { key: "7", label: "Payments", people: 1 }, { key: "8", label: "Search", people: 1 } ], payments[:held]
    end

    should "list who differs, who is blank, who was added by hand and how many join" do
      comparison = compare(matches: @matches)

      assert_equal [ @staff[1].id ], comparison.differing.map { it[:person_id] }
      assert_equal [ @staff[3].id ], comparison.blank.map { it[:person_id] }
      assert_equal [ @hand_added.id ], comparison.hand_added.map { it[:person_id] }
      assert_equal 1, comparison.joining
      assert_nil comparison.items.find { it[:key] == "9" }[:unit_id]
    end

    should "compare a member of a succeeded unit with the successor's value" do
      @values["hb-3"] = item("8", "Search")

      assert_not_includes compare(matches: @matches, resolutions: { @legacy => @search }).differing.pluck(:person_id), @staff[3].id
      assert_includes compare(matches: @matches, resolutions: { @legacy => @payments }).differing.pluck(:person_id), @staff[3].id
    end

    should "leave a unit unresolved until it is retired or succeeded into a matched unit" do
      assert_equal [ "Legacy" ], compare(matches: @matches).unresolved
      assert_equal [ "Legacy" ], compare(matches: @matches, resolutions: { @legacy => @legacy }).unresolved
      assert_empty compare(matches: @matches, resolutions: { @legacy => @search }).unresolved
      assert_empty compare(matches: @matches, resolutions: { @legacy => Hris::LevelHandover::RETIRE }).unresolved
    end

    should "leave two units matched to one value unresolved" do
      assert_equal %w[Legacy Payments Search], compare(matches: { @payments => "7", @search => "7" }).unresolved.sort
    end

    should "count a blank member of a retired unit once against the brake" do
      comparison = compare(matches: @matches, resolutions: { @legacy => Hris::LevelHandover::RETIRE })

      assert_equal [ 1, 1 ], [ comparison.memberships_ended, comparison.units_retired ]
      assert_not comparison.over_brake?
    end

    should "block a unit that can't retire today, so the handover never fails partway" do
      squad_level = SecureRandom.uuid_v7
      @structure.define_taxonomy([ { level_id: @level_id, name: "Team" }, { level_id: squad_level, name: "Squad" } ],
                                 effective_on: "2026-01-01")
      @structure.create_unit(SecureRandom.uuid_v7, "Legacy squad", level_id: squad_level, parent_id: @legacy,
                                                                   effective_on: "2026-01-01")

      comparison = compare(matches: @matches, resolutions: retire_legacy)

      assert_equal [ { unit_id: @legacy, name: "Legacy", reason: "it has live sub-units" } ], comparison.blocked
      error = assert_raises(Hris::LevelHandover::Refused) { hand_over! }
      assert_match(/Legacy \(it has live sub-units\)/, error.message)
      assert_equal "espalia", OrgTaxonomyLevel.find(@level_id).provider
    end

    should "block a unit whose last change falls after today" do
      @structure.rename_unit(@legacy, "Legacy 2027", effective_on: "2027-01-01")

      assert_equal [ "it changes on 2027-01-01" ], compare(matches: @matches, resolutions: retire_legacy).blocked.pluck(:reason)
    end

    should "block a unit whose owner changes after today" do
      @structure.add_unit_owner(@legacy, @staff[3].id, effective_on: "2027-01-01")

      assert_equal [ "it changes on 2027-01-01" ], compare(matches: @matches, resolutions: retire_legacy).blocked.pluck(:reason)
    end

    should "change its fingerprint when the HRIS changes" do
      before = compare(matches: @matches).fingerprint
      @values["hb-0"] = item("8", "Search")

      assert_not_equal before, compare(matches: @matches).fingerprint
    end

    should "refuse a level the HRIS already supplies" do
      hand_over!
      assert_raises(Hris::LevelHandover::Refused) { compare }
    end

    should "refuse a field a level may not read, before reading anyone's value" do
      salary = Hris::Field.new(id: "payroll.salary", name: "Salary", kind: :text, category: "payroll", field_type: "currency")
      adapter = FakeAdapter.new({}, [ TEAM, salary ])
      adapter.define_singleton_method(:read_field) { |*, **| raise "read a refused field" }
      handover = Hris::LevelHandover.new(@tenant, OrgTaxonomyLevel.find(@level_id), adapter:, today: TODAY)

      error = assert_raises(Hris::LevelHandover::Refused) { handover.compare(field_id: salary.id, matches: {}, resolutions: {}) }
      assert_match(/can't be used/, error.message)
    end
  end

  context "#hand_over!" do
    should "hand the level over as one cause, so memberships agree with the HRIS" do
      hand_over!

      level = OrgTaxonomyLevel.find(@level_id)
      assert_equal [ "hibob", "work.team" ], [ level.provider, level.provider_field ]
      assert_equal "work.team/7", OrgUnit.find(@payments).external_ref
      assert OrgUnit.find(@legacy).retired_on
      assert_equal @search, membership(@staff[1]).unit_id
      assert_nil membership(@staff[3])
      assert_equal [ @payments, "hibob" ], [ membership(@joiner).unit_id, membership(@joiner).provider ]
      assert_equal [ @payments, "espalia" ], [ membership(@hand_added).unit_id, membership(@hand_added).provider ]
      assert_equal "hibob", membership(@staff[0]).provider
      assert_equal 1, written_since(@before).map { it.metadata[:correlation_id] }.uniq.size
    end

    should "leave a member whose item the HRIS dropped as Espalia's, as the mirror reads it" do
      @values["hb-0"] = item("99", "Archived team")

      assert_includes compare(matches: @matches).hand_added.pluck(:person_id), @staff[0].id
      hand_over!
      assert_equal [ @payments, "espalia" ], [ membership(@staff[0]).unit_id, membership(@staff[0]).provider ]
    end

    should "read a person's rights again once for every member it takes, not once each" do
      @actor = admin_actor
      placed = counting_placements { @rereads = counting_rereads(@actor) { hand_over! } }

      assert_operator placed, :>, 1
      assert_equal 3, @rereads, "one for the retirement, one for the level's handover, one for its members"
    end

    should "succeed an unmatched unit into the one it names" do
      hand_over!(resolutions: { @legacy => @search })

      assert OrgUnit.find(@legacy).retired_on
      assert_nil membership(@staff[3])
    end

    should "read in each unit's feed as one handover, leading with it and leaving out the provider-only moves" do
      hand_over!(resolutions: { @legacy => @search })

      assert_equal "handed it to HiBob, read from work.team, moved 1 person out, and added 1 person",
        OrgUnitActivity.feed(@payments).first.summary
      assert_match(/\Ahanded it to HiBob, read from work\.team, replaced Legacy with Search/, OrgUnitActivity.feed(@search).first.summary)
      assert_not_includes OrgUnitActivity.feed(@search).first.summary, "changed the terms"
    end

    should "refuse while the units, members or history are rebuilt, writing nothing" do
      fingerprint = compare(matches: @matches, resolutions: retire_legacy).fingerprint
      before = Rails.configuration.event_store.read.backward.limit(1).first.event_id

      [ OrgGraph::Projections::Structure, OrgGraph::Projections::Members, OrgGraph::Projections::History ].each do |projection|
        level = handover
        while_rebuilding(@tenant, projection) do
          assert_raises(ProjectionVersion::Rebuilding) do
            level.hand_over!(field_id: TEAM.id, matches: @matches, resolutions: retire_legacy, fingerprint:, actor: @actor)
          end
          replay(@tenant, projection)
        end
      end

      assert_empty written_since(before)
      assert_equal "espalia", OrgTaxonomyLevel.find(@level_id).provider
    end

    should "refuse a comparison that has gone stale, writing nothing" do
      fingerprint = compare(matches: @matches, resolutions: retire_legacy).fingerprint
      @values["hb-0"] = item("8", "Search")

      assert_raises(Hris::LevelHandover::Refused) { hand_over!(fingerprint:) }
      assert_equal "espalia", OrgTaxonomyLevel.find(@level_id).provider
    end

    should "refuse while a unit is unresolved" do
      error = assert_raises(Hris::LevelHandover::Refused) { hand_over!(resolutions: {}) }

      assert_match(/Legacy/, error.message)
    end

    context "over the brake" do
      setup do
        @crowd = Array.new(8) { |index| recorded_person("hb-crowd-#{index}").tap { join(it, @legacy) } }
      end

      should "refuse without the counts the comparison showed, naming them" do
        error = assert_raises(Hris::LevelHandover::Refused) { hand_over! }

        assert_match(/ends 9 memberships and retires 1 units/, error.message)
        assert_equal "espalia", OrgTaxonomyLevel.find(@level_id).provider
      end

      should "refuse a count that differs" do
        assert_raises(Hris::LevelHandover::Refused) { hand_over!(confirm: { memberships_ended: 8, units_retired: 1 }) }
      end

      should "hand over once both counts are confirmed" do
        hand_over!(confirm: { memberships_ended: 9, units_retired: 1 })

        assert(@crowd.none? { membership(it) })
        assert_equal "hibob", OrgTaxonomyLevel.find(@level_id).provider
      end
    end
  end

  context "with the clock moving before each person write" do
    setup do
      tick = -> { travel 2.seconds }
      @hook = Module.new { define_method(:with_person) { |*args, **kwargs, &block| tick.call.then { super(*args, **kwargs, &block) } } }
      OrgGraph::Repository.prepend(@hook)
    end

    teardown { @hook.send(:define_method, :with_person) { |*args, **kwargs, &block| super(*args, **kwargs, &block) } }

    should "learn a hand-over at one moment, its retirements and members' writes with it" do
      hand_over!

      written = written_since(@before)
      assert(written.any? { it.class.name.demodulize.start_with?("Membership") })
      assert_equal 1, written.map(&:timestamp).uniq.size
    end

    should "learn a hand-back at one moment, with the members it gives back to Espalia" do
      hand_over!
      before = Rails.configuration.event_store.read.backward.limit(1).first.event_id
      handover.hand_back!(fingerprint: handover.compare_handback.fingerprint, actor: @actor)

      written = written_since(before)
      assert(written.any? { it.class.name.demodulize.start_with?("Membership") })
      assert_equal 1, written.map(&:timestamp).uniq.size
    end
  end

  context "#hand_back!" do
    setup { hand_over! }

    should "keep units and memberships, and leave the retirement standing" do
      handback = handover.compare_handback
      handover.hand_back!(fingerprint: handback.fingerprint, actor: @actor)

      assert_equal [ "espalia", nil ], OrgTaxonomyLevel.find(@level_id).then { [ it.provider, it.provider_field ] }
      assert_nil OrgUnit.find(@payments).external_ref
      assert OrgUnit.find(@legacy).retired_on
      assert_equal [ @payments, "espalia" ], [ membership(@joiner).unit_id, membership(@joiner).provider ]
    end

    should "read a person's rights again once for every member it places, not once each" do
      actor = admin_actor
      placed = counting_placements do
        @rereads = counting_rereads(actor) { handover.hand_back!(fingerprint: handover.compare_handback.fingerprint, actor:) }
      end

      assert_operator placed, :>, 1
      assert_equal 2, @rereads, "one for the level's hand-back, one for its members"
    end

    should "refuse a caller whose admin role was taken away after the level was handed back, placing no member" do
      actor = admin_actor
      fingerprint = handover.compare_handback.fingerprint
      error = nil

      placed = counting_placements do
        after_hand_back_level(-> { TenantUser.where(id: actor.tenant_user.id).update_all(role: "member") }) do
          error = assert_raises(OrgGraph::Authorization::Refused) { handover.hand_back!(fingerprint:, actor:) }
        end
      end
      assert_match "can change this membership", error.message
      assert_equal 0, placed
    end

    should "forget the parents the HRIS was reading for its units" do
      HrisUnitParentProposal.create!(unit_id: @payments, parent_id: SecureRandom.uuid_v7, first_seen_on: TODAY)

      handover.hand_back!(fingerprint: handover.compare_handback.fingerprint, actor: @actor)

      assert_not HrisUnitParentProposal.exists?(unit_id: @payments)
    end

    should "clear the in-structure sync issues of the level's units, retired ones too, and no others" do
      elsewhere = SecureRandom.uuid_v7
      [ @payments, @search, @legacy, elsewhere ].each { create(:hris_sync_issue, unit_id: it) }

      handover.hand_back!(fingerprint: handover.compare_handback.fingerprint, actor: @actor)

      assert_equal [ elsewhere ], HrisSyncIssue.pluck(:unit_id)
    end

    should "refuse while the members are rebuilt" do
      fingerprint = handover.compare_handback.fingerprint
      before = Rails.configuration.event_store.read.backward.limit(1).first.event_id

      while_rebuilding(@tenant, OrgGraph::Projections::Members) do
        assert_raises(ProjectionVersion::Rebuilding) { handover.hand_back!(fingerprint:, actor: @actor) }
      end

      assert_empty written_since(before)
    end

    should "refuse a stale comparison" do
      fingerprint = handover.compare_handback.fingerprint
      join(recorded_person("hb-late"), @payments, provider: "hibob")

      assert_raises(Hris::LevelHandover::Refused) { handover.hand_back!(fingerprint:, actor: @actor) }
    end
  end

  private

  def handover = Hris::LevelHandover.new(@tenant, OrgTaxonomyLevel.find(@level_id), adapter: FakeAdapter.new(readings, [ TEAM ]), today: TODAY)

  def readings = @values

  def compare(matches: {}, resolutions: {}) = handover.compare(field_id: TEAM.id, matches:, resolutions:)

  def retire_legacy = { @legacy => Hris::LevelHandover::RETIRE }

  def admin_actor
    admin = create(:tenant_user, tenant: @tenant, role: :admin)
    AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
  end

  # @return [Integer] how often the block reread the actor
  def counting_rereads(actor)
    rereads = 0
    reread = actor.method(:reread)
    actor.stub(:reread, -> { rereads += 1; reread.call }) { yield }
    rereads
  end

  # Runs the change once the structure's hand-back has passed its own check,
  # so only the members' check can catch it.
  def after_hand_back_level(change)
    original = OrgGraph::StructureCommandHandler.instance_method(:hand_back_level)
    OrgGraph::StructureCommandHandler.define_method(:hand_back_level) do |*args, **options|
      original.bind_call(self, *args, **options).tap { change.call }
    end
    yield
  ensure
    OrgGraph::StructureCommandHandler.define_method(:hand_back_level, original)
  end

  # Counted as each returns, since the test's transaction rolls a refused
  # hand-back's writes away.
  #
  # @return [Integer] how many memberships the block placed through a person's handler
  def counting_placements
    placed = 0
    original = OrgGraph::CommandHandler.instance_method(:set_membership)
    OrgGraph::CommandHandler.define_method(:set_membership) do |*args, **options|
      original.bind_call(self, *args, **options).tap { placed += 1 unless system? }
    end
    yield
    placed
  ensure
    OrgGraph::CommandHandler.define_method(:set_membership, original)
  end

  def hand_over!(resolutions: retire_legacy, confirm: {}, fingerprint: nil)
    fingerprint ||= compare(matches: @matches, resolutions:).fingerprint
    @before = Rails.configuration.event_store.read.backward.limit(1).first&.event_id
    handover.hand_over!(field_id: TEAM.id, matches: @matches, resolutions:, fingerprint:, confirm:, actor: @actor)
  end

  def written_since(event_id)
    Rails.configuration.event_store.read.from(event_id).to_a
  end

  def item(id, label) = Hris::FieldValue.new(state: :value, id:, label:)

  def recorded_person(external_id)
    person = create(:person, tenant: @tenant, hris_source: "hibob", external_id:)
    @people.record_person(person.id, provider: "hibob", effective_on: "2026-11-01", employment_status: "employed")
    person
  end

  def join(person, unit_id, provider: "espalia")
    @people.set_membership(person.id, unit_id, provider:, effective_on: "2026-11-01")
  end

  def membership(person)
    OrgMembership.in_live_units.find_by(person_id: person.id, unit_id: OrgUnit.where(level_id: @level_id))
  end
end
