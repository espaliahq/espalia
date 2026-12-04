# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class OrgGraph::PersonLevelsTest < ActiveSupport::TestCase
  include RebuildLock

  HIBOB = { provider: "hibob", effective_on: "2026-02-01" }.freeze

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @tenant.claim_hris_facts!
    @people = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      @ada = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-ada", hris_level_ordinal: 5)
      @lin = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-lin", hris_level_ordinal: 2)
      @people.record_person(@ada.id, **HIBOB, employment_status: "employed", level: "5")
      @people.record_person(@lin.id, **HIBOB, employment_status: "employed", level: "Senior")
    end
  end

  should "read the HRIS level column for a tenant the feed doesn't place people for" do
    levels = levels_of(@ada, @lin)

    assert_equal [ 5, 2 ], [ levels[@ada.id], levels[@lin.id] ]
    assert_not levels.rebuilding?
  end

  context "for a fed tenant" do
    setup { @tenant.update!(person_development_fed_at: Time.current) }

    should "read the level fact in effect today, from the provider the workspace set" do
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .set_fact_provider("level", "espalia", effective_on: Date.current)
        @people.change_level(@ada.id, "6", provider: "espalia", effective_on: Date.current)
        @people.change_level(@ada.id, "7", provider: "espalia", effective_on: Date.current + 1)
      end

      assert_equal 6, levels_of(@ada)[@ada.id]
    end

    should "read the level on the day the feed places people by, whatever the tenant's time zone" do
      @tenant.update!(time_zone: "Pacific/Auckland")
      travel_to Time.utc(2026, 12, 4, 21) do
        as_tenant do
          OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
            .set_fact_provider("level", "espalia", effective_on: Date.current)
          @people.change_level(@ada.id, "6", provider: "espalia", effective_on: Date.current)
          @people.change_level(@ada.id, "7", provider: "espalia", effective_on: Date.current + 1)
        end
        feed_level = as_tenant { OrgGraph::Repository.new.load_person(@ada.id).fact(:level) }

        assert_equal Date.new(2026, 12, 5), @tenant.today
        assert_equal [ 6, 6 ], [ levels_of(@ada)[@ada.id], OrgGraph::LevelLabel.ordinal(feed_level) ]
      end
    end

    should "say whether the tenant's levels are withheld for a rebuild" do
      assert_not OrgGraph::PersonLevels.rebuilding?(@tenant)
      while_rebuilding(@tenant, OrgGraph::Projections::History) { assert OrgGraph::PersonLevels.rebuilding?(@tenant) }
    end

    should "read a zero-padded label as its decimal number, as the feed does" do
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .set_fact_provider("level", "espalia", effective_on: Date.current)
        @people.change_level(@ada.id, "08", provider: "espalia", effective_on: Date.current)
        @people.change_level(@lin.id, "010", provider: "espalia", effective_on: Date.current)
      end

      levels = levels_of(@ada, @lin)
      assert_equal [ 8, 10 ], [ levels[@ada.id], levels[@lin.id] ]
    end

    should "give no level for a label that isn't a number" do
      assert_nil levels_of(@lin)[@lin.id]
    end

    should "read every person's level in one query" do
      levels = OrgGraph::PersonLevels.new([ @ada, @lin ], tenant: @tenant)

      assert_queries_match(/FROM "org_fact_periods"/, count: 1) { as_tenant { [ levels[@ada.id], levels[@lin.id] ] } }
    end

    should "give no level, not the HRIS level column, while the history projection is being rebuilt" do
      while_rebuilding(@tenant, OrgGraph::Projections::History) do
        levels = levels_of(@ada, @lin)

        assert_equal [ nil, nil ], [ levels[@ada.id], levels[@lin.id] ]
        assert levels.rebuilding?
      end
    end
  end

  private

  def levels_of(*people) = as_tenant { OrgGraph::PersonLevels.new(people, tenant: @tenant).tap(&:rebuilding?) }

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
end
