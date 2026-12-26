# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"
require_relative "../../support/stranded_membership"

class OrgGraph::StrandedMembershipsTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include RebuildLock
  include StrandedMembership

  RETIRED_ON = "2026-06-30"

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
  end

  context "a unit retired on its own" do
    setup { without_the_retire_handler { as_tenant { @structure.retire_unit(@org[:platform], effective_on: RETIRED_ON) } } }

    should "count the memberships left open in it" do
      assert_equal 2, stranded.count
    end

    should "end each on the retirement date, in each member's stream" do
      assert_equal OrgGraph::StrandedMemberships::Outcome.new(ended: 2, moved: 0, skipped: 0, failed: 0, left_open: 0, unrecorded: 0), stranded.close!

      %i[ada brook].each do |name|
        ended = events(name).grep(OrgGraph::Events::MembershipEnded).sole
        assert_equal [ @org[:platform], RETIRED_ON ], ended.data.values_at(:unit_id, :effective_on)
      end
      assert_equal 0, stranded.count
      as_tenant { assert_equal [ @org[:checkout] ], OrgMembership.where(person_id: @org[:brook].id).pluck(:unit_id) }
    end

    should "find nothing to close the second time, and write nothing" do
      stranded.close!

      assert_no_difference -> { Rails.configuration.event_store.read.count } do
        assert_equal OrgGraph::StrandedMemberships::Outcome.new(ended: 0, moved: 0, skipped: 0, failed: 0, left_open: 0, unrecorded: 0), stranded.close!
      end
    end

    should "leave open, and still count, a membership the person's history doesn't hold" do
      as_tenant do
        OrgMembership.create!(person_id: @org[:cyril].id, unit_id: @org[:platform], provider: "espalia",
                              member_since: "2026-01-01", effective_on: "2026-01-01")
      end

      assert_equal OrgGraph::StrandedMemberships::Outcome.new(ended: 2, moved: 0, skipped: 0, failed: 0, left_open: 1, unrecorded: 0), stranded.close!
      assert_equal 1, stranded.count
      assert_empty events(:cyril).grep(OrgGraph::Events::MembershipEnded)
    end

    should "leave open, and count apart, memberships in a unit the structure stream never retired" do
      as_tenant { OrgUnit.where(id: @org[:checkout]).update_all(retired_on: RETIRED_ON) }

      assert_equal OrgGraph::StrandedMemberships::Outcome.new(ended: 2, moved: 0, skipped: 0, failed: 0, left_open: 0, unrecorded: 2), stranded.close!
      assert_equal 2, stranded.count
      assert_empty events(:cyril).grep(OrgGraph::Events::MembershipEnded)
    end

    should "refuse to count or close while the member list is rebuilt, and write nothing" do
      while_rebuilding(@tenant, OrgGraph::Projections::Members) do
        assert_raises(ProjectionVersion::Rebuilding) { stranded.count }
        assert_raises(ProjectionVersion::Rebuilding) { stranded.close! }
      end
      assert_empty events(:ada).grep(OrgGraph::Events::MembershipEnded)
    end

    should "refuse to count or close while the structure is rebuilt, and write nothing" do
      while_rebuilding(@tenant, OrgGraph::Projections::Structure) do
        assert_raises(ProjectionVersion::Rebuilding) { stranded.count }
        assert_raises(ProjectionVersion::Rebuilding) { stranded.close! }
      end
      assert_empty events(:ada).grep(OrgGraph::Events::MembershipEnded)
    end
  end

  context "a unit retired into a single successor" do
    setup do
      without_the_retire_handler do
        as_tenant do
          @structure.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @org[:platform] ], successor_ids: [ @org[:checkout] ],
                                                             effective_on: RETIRED_ON, retire_predecessors: true)
        end
      end
    end

    should "move a member to it, and end one it already holds" do
      assert_equal OrgGraph::StrandedMemberships::Outcome.new(ended: 1, moved: 1, skipped: 0, failed: 0, left_open: 0, unrecorded: 0), stranded.close!

      moved = events(:ada).grep(OrgGraph::Events::MembershipMoved).sole
      assert_equal [ @org[:platform], @org[:checkout], RETIRED_ON ], moved.data.values_at(:from_unit_id, :unit_id, :effective_on)
      assert_equal @org[:platform], events(:brook).grep(OrgGraph::Events::MembershipEnded).sole.data[:unit_id]
      assert_equal 0, stranded.count
    end

    should "carry the retirement as the move's cause, as the handler does" do
      stranded.close!

      retired = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))
                     .of_type([ OrgGraph::Events::UnitRetired ]).to_a.sole
      moved = events(:ada).grep(OrgGraph::Events::MembershipMoved).sole
      assert_equal retired.metadata[:correlation_id] || retired.event_id, moved.metadata[:correlation_id]
    end

    should "end the memberships once the successor has retired too" do
      as_tenant do
        @structure.retire_unit(@org[:payments], effective_on: "2026-07-31")
        @structure.retire_unit(@org[:checkout], effective_on: "2026-07-31")
      end

      outcome = stranded.close!

      assert_equal [ 0, 0 ], [ outcome.moved, outcome.failed ]
      assert_empty events(:ada).grep(OrgGraph::Events::MembershipMoved)
      assert_equal 0, stranded.count
    end
  end

  context "a unit split between successors" do
    setup do
      without_the_retire_handler do
        as_tenant do
          @structure.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @org[:platform] ],
                                                             successor_ids: [ @org[:checkout], @org[:payments] ],
                                                             effective_on: RETIRED_ON, retire_predecessors: true)
        end
      end
    end

    should "end the memberships, guessing no successor" do
      assert_equal 2, stranded.close!.ended
      assert_empty events(:ada).grep(OrgGraph::Events::MembershipMoved)
    end
  end

  context "a unit retired into one another provider supplies" do
    setup do
      @org[:ada].update_columns(hris_source: "hibob", external_id: "hb-ada")
      without_the_retire_handler do
        as_tenant do
          @structure.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @org[:platform] ], successor_ids: [ @org[:engineering] ],
                                                             effective_on: RETIRED_ON, retire_predecessors: true)
        end
      end
    end

    should "end a membership that provider refuses to take, and move the rest" do
      assert_equal OrgGraph::StrandedMemberships::Outcome.new(ended: 1, moved: 1, skipped: 0, failed: 0, left_open: 0, unrecorded: 0), stranded.close!

      assert_empty events(:ada).grep(OrgGraph::Events::MembershipMoved)
      assert_equal @org[:platform], events(:ada).grep(OrgGraph::Events::MembershipEnded).sole.data[:unit_id]
      assert_equal @org[:engineering], events(:brook).grep(OrgGraph::Events::MembershipMoved).sole.data[:unit_id]
    end
  end

  private

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def stranded = OrgGraph::StrandedMemberships.new(@tenant)

  def events(name)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[name].id, tenant: @tenant)).to_a
  end
end
