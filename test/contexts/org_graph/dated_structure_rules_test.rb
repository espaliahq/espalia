# frozen_string_literal: true

require "test_helper"

# A reorganisation shaped like the real case
# ([#498](https://github.com/espaliahq/espalia/issues/498)): on one day a
# top-level Business declares its own structure, and two top-level Divisions
# with Teams beneath them move into it. Ops then leaves and comes back, the
# structure's rules loosen, and it is withdrawn and declared again. The stream
# was recorded before structures kept dated rules.
class OrgGraph::DatedStructureRulesTest < ActiveSupport::TestCase
  FIXTURE = JSON.parse(Rails.root.join("test/fixtures/files/event_store/one_day_reorganisation.json").read)
  FIXTURE_TENANT = "01a1d95d-7b58-71c7-b4a0-9a980c3e2b2b"
  Stored = TeamPlanning::NameSealing::StoredEvent

  BUSINESS, DIVISION, TEAM, AREA, CREW, AREA2, CREW2 = (1..7).map { "01a1d95d-0003-7000-8000-00000000000#{it}" }
  RETAIL, OPS, BILLING, SALES, FIELD, DESK, LEADS = (1..7).map { "01a1d95d-0004-7000-8000-00000000000#{it}" }

  # What the code before
  # [#498](https://github.com/espaliahq/espalia/issues/498) read from
  # this stream.
  UNITS = [ [ "Billing", OPS, CREW2 ], [ "Desk", OPS, CREW2 ], [ "Field", SALES, CREW2 ], [ "Leads", SALES, CREW2 ],
            [ "Ops", RETAIL, AREA2 ], [ "Retail", nil, BUSINESS ], [ "Sales", RETAIL, AREA2 ] ].freeze
  KINDS = [ [ AREA2, "Area", RETAIL, [], true ], [ CREW2, "Crew", RETAIL, [ AREA2, CREW2 ], false ],
            [ BUSINESS, "Business", nil, nil, nil ], [ DIVISION, "Division", nil, nil, nil ], [ TEAM, "Team", nil, nil, nil ] ].freeze

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    stream = as_tenant { EventStreamNaming.org_structure_stream }
    FIXTURE.each.with_index do |event, position|
      Stored.create!(event.slice("event_id", "event_type", "data", "created_at", "valid_at")
                          .merge("metadata" => event["metadata"].sub(FIXTURE_TENANT, @tenant.id)))
      Stored.connection.exec_insert(
        "INSERT INTO event_store_events_in_streams (stream, position, event_id, created_at) VALUES ($1, $2, $3, $4)", "Stream",
        [ stream, position, event["event_id"], event["created_at"] ]
      )
    end
    as_tenant { OrgGraph::Projections::Structure.reset!(tenant: @tenant) }
    Projections::Replayer.replay(projection_class: OrgGraph::Projections::Structure, tenant: @tenant)
  end

  should "replay to the state the code before dated rules read" do
    as_tenant do
      assert_equal UNITS, OrgUnit.order(:name).map { [ it.name, it.parent_id, it.level_id ] }
      assert_equal KINDS, OrgTaxonomyLevel.order(:structure_unit_id, :position).map { [ it.id, it.name, it.structure_unit_id, it.parent_level_ids, it.top ] }
      assert_equal [ RETAIL ] * 6, [ OPS, BILLING, SALES, FIELD, DESK, LEADS ].map { structure.structure_in_force(it) }
      assert_empty structure.misplaced_units
    end
  end

  context "a change dated before a unit joined the structure" do
    should "be refused for a unit its ancestor carried in, naming the day it moved" do
      assert_equal "Field joined Retail's structure on 2026-11-10, so date the change then or later",
                   refusal { @handler.move_unit(FIELD, OPS, effective_on: "2026-11-09") }
      assert_equal "Field joined Retail's structure on 2026-11-10, so date the change then or later",
                   refusal { create_unit("Pocket", CREW2, parent_id: FIELD, on: "2026-11-09") }
    end

    # A unit created inside the structure joins it the day it is created, so
    # the creation check is the one that speaks first.
    should "take a unit created inside it as joining on its own creation day" do
      assert_equal "The parent unit was created on 2026-11-11",
                   refusal { @handler.move_unit(FIELD, LEADS, effective_on: "2026-11-10") }
      assert_equal "On 2026-11-11, Crew couldn't sit under Crew, so the change can't be dated before its rules allowed it",
                   refusal { @handler.move_unit(FIELD, LEADS, effective_on: "2026-11-11") }
    end

    should "be refused for a unit that left and came back, naming the later join" do
      assert_equal "Billing joined Retail's structure on 2026-11-14, so date the change then or later",
                   refusal { create_unit("Pocket", CREW2, parent_id: BILLING, on: "2026-11-13") }
      assert_equal "Desk joined Retail's structure on 2026-11-14, so date the change then or later",
                   refusal { create_unit("Pocket", CREW2, parent_id: DESK, on: "2026-11-11") }
    end
  end

  context "a change dated on or after the join" do
    should "answer to the structure's rules on its date" do
      assert_equal "On 2026-11-11, Crew couldn't sit under Crew, so the change can't be dated before its rules allowed it",
                   refusal { @handler.move_unit(FIELD, LEADS, effective_on: "2026-11-11") }

      as_tenant { @handler.move_unit(FIELD, LEADS, effective_on: "2026-11-17") }
      assert_equal LEADS, structure.unit(FIELD).parent_id
    end

    should "be refused while it holds across a day the structure stood withdrawn, naming the day it was declared again" do
      assert_equal "Retail's structure stood withdrawn on 2026-11-15, so date the change 2026-11-17 or later",
                   refusal { @handler.move_unit(FIELD, LEADS, effective_on: "2026-11-13") }
      assert_equal "Retail's structure stood withdrawn on 2026-11-16, so date the change 2026-11-17 or later",
                   refusal { @handler.move_unit(FIELD, LEADS, effective_on: "2026-11-16") }

      as_tenant { @handler.move_unit(FIELD, OPS, effective_on: "2026-11-17") }
      assert_equal OPS, structure.unit(FIELD).parent_id
    end
  end

  private

  def refusal(&change)
    assert_raises(RuntimeError) { as_tenant(&change) }.message
  end

  def create_unit(name, level_id, parent_id:, on:)
    @handler.create_unit(SecureRandom.uuid_v7, name, level_id:, parent_id:, effective_on: on)
  end

  def structure = as_tenant { OrgGraph::Repository.new.load_structure }

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
