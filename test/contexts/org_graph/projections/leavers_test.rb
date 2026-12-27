# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/rebuild_lock"
require_relative "../../../support/projection_replay"
require_relative "../../../support/older_org_graph_streams"

class OrgGraph::Projections::LeaversTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include RebuildLock
  include OlderOrgGraphStreams

  ESPALIA = { provider: "espalia" }.freeze
  TODAY = Date.new(2033, 6, 1)

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      @ada, @grace, @linus, @hedy = create_list(:person, 4, tenant: @tenant)
      [ @ada, @grace, @linus, @hedy ].each do |person|
        @handler.record_person(person.id, **ESPALIA, effective_on: "2020-01-01", employment_status: "employed")
      end
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def leave(person, on) = as_tenant { @handler.leave(person.id, **ESPALIA, effective_on: on) }

  def due(on: TODAY) = as_tenant { OrgLeaver.due_to_be_forgotten(@tenant.reload, on:) }

  def correct(person, left_on, provider: "espalia", on: "2027-03-01")
    as_tenant { @handler.sync_person(person.id, provider:, effective_on: on, employment_status: "left", left_on:) }
  end

  def left_on(person) = as_tenant { OrgLeaver.find_by(person_id: person.id)&.left_on }

  def moved_earlier(*people) = as_tenant { OrgLeaver.moved_earlier(people.map(&:id)) }

  context "with the default seven years" do
    should "list a leaver once seven years have passed since they left, and nobody else" do
      leave(@ada, "2026-05-31")
      leave(@grace, "2026-06-01")
      leave(@linus, "2026-06-02")

      assert_equal [ @ada.id, @grace.id ], due
      assert_equal 2, due.size
    end

    should "not list someone who returned" do
      leave(@ada, "2024-01-01")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2025-01-01") }

      assert_empty due
    end

    should "drop someone once they are forgotten" do
      leave(@ada, "2024-01-01")
      as_tenant { @handler.forget_person(@ada.id, effective_on: TODAY, reason: "retention", retention_years: 7) }

      assert_empty due
    end

    should "count from a corrected leaving date" do
      leave(@ada, "2027-01-01")
      as_tenant do
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2027-02-01", employment_status: "left",
                                               left_on: "2026-01-01")
      end

      assert_equal [ @ada.id ], due
    end

    should "count a leaver the provider stopped returning from the day the sync noticed" do
      as_tenant { @handler.record_absence(@ada.id, **ESPALIA, effective_on: "2026-06-01") }

      assert_empty due(on: TODAY - 1)
      assert_equal [ @ada.id ], due
    end

    should "count someone first recorded as a leaver from their leaving date, or the day they were recorded" do
      as_tenant do
        kept, undated = create_list(:person, 2, tenant: @tenant)
        @handler.record_person(kept.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                                 started_on: "2020-01-01", left_on: "2025-01-01")
        @handler.record_person(undated.id, **ESPALIA, effective_on: "2027-01-01", employment_status: "left")

        assert_equal({ kept.id => Date.new(2025, 1, 1), undated.id => Date.new(2027, 1, 1) },
                     OrgLeaver.where(person_id: [ kept.id, undated.id ]).pluck(:person_id, :left_on).to_h)
      end
    end

    should "leave another tenant's leavers out" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        neighbour = create(:person, tenant: other)
        @handler.record_person(neighbour.id, **ESPALIA, effective_on: "2020-01-01", employment_status: "left",
                                                      left_on: "2020-01-01")
      end

      assert_empty due
    end
  end

  should "follow the tenant's own period" do
    leave(@ada, "2030-05-31")
    TenantSettings::CommandHandler.new(@tenant).set_retention_period(3)

    assert_equal [ @ada.id ], due
  end

  should "list nobody while the tenant keeps leavers for ever" do
    leave(@ada, "2020-02-01")
    TenantSettings::CommandHandler.new(@tenant).set_retention_period(nil)

    assert_empty due
  end

  context "a return a leaving withdrew" do
    setup do
      leave(@ada, "2026-04-30")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-09-01") }
      travel 1.day
      leave(@ada, "2026-08-31")
    end

    should "count from the leaving the return followed, as History dates the absence" do
      assert_equal Date.new(2026, 4, 30), left_on(@ada)
      assert_empty due(on: Date.new(2033, 4, 29))
      assert_equal [ @ada.id ], due(on: Date.new(2033, 4, 30))
    end

    should "count from a correction made while the return is withdrawn" do
      travel 1.day
      leave(@ada, "2026-07-31")

      assert_equal Date.new(2026, 7, 31), left_on(@ada)
    end

    should "count from an older stream's withdrawing leaving earlier than the one the return followed" do
      as_tenant do
        @handler.leave(@grace.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@grace.id, **ESPALIA, effective_on: "2026-09-01")
        append_leaving_only_older_streams_hold(@grace.id, effective_on: "2026-03-31")
      end

      assert_equal Date.new(2026, 3, 31), left_on(@grace)
    end

    should "count from the day someone was recorded as a leaver with no date, once a leaving withdraws their return" do
      recorded = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @handler.record_person(recorded.id, **ESPALIA, effective_on: "2026-04-30", employment_status: "left")
        @handler.return_to_work(recorded.id, **ESPALIA, effective_on: "2026-09-01")
      end
      travel 1.day
      leave(recorded, "2026-08-31")

      assert_equal Date.new(2026, 4, 30), left_on(recorded)
    end

    should "count from a leaving after a new return ends the absence" do
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-10-01") }
      travel 1.day
      leave(@ada, "2026-11-30")

      assert_equal Date.new(2026, 11, 30), left_on(@ada)
    end

    should "rebuild the same rows" do
      before = snapshot_read_models(OrgGraph::Projections::Leavers, @tenant)
      OrgGraph::Projections::Leavers.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::Leavers, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::Leavers, @tenant)
      assert_equal Date.new(2026, 4, 30), left_on(@ada)
    end
  end

  context "rebuild contract" do
    should "reset! + replay produce identical read-model state, including the stable ids" do
      leave(@ada, "2026-01-01")
      leave(@grace, "2025-01-01")
      as_tenant { @handler.return_to_work(@grace.id, **ESPALIA, effective_on: "2025-06-01") }
      leave(@linus, "2026-03-01")
      as_tenant do
        @handler.sync_person(@linus.id, **ESPALIA, effective_on: "2026-04-01", employment_status: "left",
                                                 left_on: "2026-02-01")
      end

      before = snapshot_read_models(OrgGraph::Projections::Leavers, @tenant)
      assert_equal 2, before[:leavers].size

      OrgGraph::Projections::Leavers.reset!(tenant: @tenant)
      as_tenant { assert_equal 0, OrgLeaver.count }
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::Leavers, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::Leavers, @tenant)
    end
  end
  context "#moved_earlier" do
    should "give the date of a leaving that withdrew a return and counts from the leaving the return followed" do
      leave(@ada, "2026-04-30")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-09-01") }
      travel 1.day
      leave(@ada, "2026-08-31")

      assert_equal({ @ada.id => Date.new(2026, 8, 31) }, moved_earlier(@ada))
    end

    should "clear a withdrawing leaving's date once a later leaving counts from its own date" do
      leave(@ada, "2026-04-30")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-09-01") }
      travel 1.day
      leave(@ada, "2026-08-31")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-10-01") }
      travel 1.day
      leave(@ada, "2026-11-30")

      assert_empty moved_earlier(@ada)
      assert_nil as_tenant { OrgLeaver.find_by(person_id: @ada.id).withdrawing_left_on }
    end

    should "give the date a leaving was moved earlier from in Espalia" do
      leave(@ada, "2027-01-01")
      correct(@ada, "2026-01-01")

      assert_equal({ @ada.id => Date.new(2027, 1, 1) }, moved_earlier(@ada))
    end

    should "leave out a leaver whose earlier spell's leaving was moved, but not their current one" do
      leave(@ada, "2022-01-01")
      correct(@ada, "2020-01-01", on: "2022-02-01")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2021-01-01") }
      leave(@ada, "2027-01-01")

      assert_empty moved_earlier(@ada)
    end

    should "give the date of a leaving recorded without one, as this projection reads it" do
      as_tenant do
        @handler.sync_person(@ada.id, provider: "espalia", effective_on: "2027-01-01", employment_status: "left")
      end
      correct(@ada, "2026-01-01")

      assert_equal({ @ada.id => Date.new(2027, 1, 1) }, moved_earlier(@ada))
    end

    should "give a leaving recorded without a date that was moved one day earlier" do
      as_tenant do
        @handler.sync_person(@ada.id, provider: "espalia", effective_on: "2027-01-01", employment_status: "left")
      end
      correct(@ada, "2026-12-31")

      assert_equal({ @ada.id => Date.new(2027, 1, 1) }, moved_earlier(@ada))
    end

    should "refuse while History is being rebuilt" do
      leave(@ada, "2027-01-01")
      correct(@ada, "2026-01-01")

      while_rebuilding(@tenant, OrgGraph::Projections::History) do
        assert_raises(ProjectionVersion::Rebuilding) { moved_earlier(@ada) }
      end
    end

    should "leave out a leaving moved later, or never moved" do
      leave(@ada, "2026-01-01")
      correct(@ada, "2027-01-01")
      leave(@grace, "2026-01-01")

      assert_empty moved_earlier(@ada, @grace)
    end

    should "follow only the latest move" do
      leave(@ada, "2027-01-01")
      correct(@ada, "2025-01-01")
      correct(@ada, "2026-01-01", on: "2027-04-01")

      assert_empty moved_earlier(@ada)
    end

    should "give the date before the latest move when a leaving moved earlier twice" do
      leave(@ada, "2027-01-01")
      correct(@ada, "2026-06-01")
      correct(@ada, "2026-01-01", on: "2027-04-01")

      assert_equal({ @ada.id => Date.new(2026, 6, 1) }, moved_earlier(@ada))
    end

    should "leave out a leaving the HRIS moved earlier" do
      synced = as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2020-01-01")
        create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-9").tap do |person|
          @handler.sync_person(person.id, provider: "hibob", effective_on: "2020-01-01", employment_status: "employed")
        end
      end
      correct(synced, "2027-01-01", provider: "hibob", on: "2027-01-02")
      correct(synced, "2026-01-01", provider: "hibob")

      assert_empty moved_earlier(synced)
    end

    should "ask about nobody when given nobody" do
      assert_empty moved_earlier
    end
  end
end
