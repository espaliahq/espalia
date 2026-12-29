# frozen_string_literal: true

require "test_helper"

# A leaver first recorded with a termination date still to come keeps the
# date the evidence gives today and holds the later one as upcoming.
class OrgGraph::UpcomingLeavingAtFirstRecordTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @today = @tenant.today
    @terminates = @today + 30
    as_tenant do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .claim_facts(OrgGraph::StructureAggregate::HRIS_FACTS, "hibob", effective_on: @today - 1)
      @leaver = create(:person, tenant: @tenant, status: "inactive", external_id: "bob-3", hris_source: "hibob",
                                hris_raw_data: { "internal" => { "terminationDate" => @terminates.iso8601 } })
      @leaver.update_columns(updated_at: Time.zone.parse("2025-06-30 10:00"))
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def person = as_tenant { OrgGraph::Repository.new.load_person(@leaver.id) }

  def held_digest
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@leaver.id, tenant: @tenant))
         .of_type(OrgGraph::Events::UpcomingLeavingDateRecorded).last.data[:connection_digest]
  end

  def record = as_tenant { @handler.record_person(@leaver.id, **OrgGraph::PeopleCutover.row_facts(@leaver.reload, on: @today)) }

  def sync(**facts)
    as_tenant do
      @handler.sync_person(@leaver.id, provider: "hibob", effective_on: @today, employment_status: "left", syncing_as: -> { Tenant::HrisConnection.new(digest: "account", legacy_digest: nil) }, **facts)
    end
  end

  def apply(today, connection: @tenant.hris_connection)
    as_tenant { @handler.apply_upcoming_leaving(@leaver.id, today:, connected_as: -> { Tenant::HrisSync.new(connection:, writes: true) }) }
  end

  context "recording a leaver from their row" do
    should "date the leaving by the row and hold the later termination date, stamped with the account saved now" do
      record

      assert_equal [ Date.new(2025, 6, 30), "hibob" ], [ person.left_on, person.upcoming_leaving[:provider] ]
      assert_equal [ @terminates, @tenant.hris_connection.digest ], [ person.upcoming_leaving[:left_on], held_digest ]
    end

    should "correct the leaving to the termination date once its day comes" do
      record

      assert_equal :applied, apply(@terminates)
      assert_equal @terminates, person.left_on
    end

    should "drop the termination date once another account is saved" do
      record

      assert as_tenant { @handler.drop_disconnected_upcoming_leaving(@leaver.id, provider: "hibob", today: @today, connected_as: -> { Tenant::HrisConnection.new(digest: "another", legacy_digest: nil) }) }
      assert_nil person.upcoming_leaving
    end

    should "hold no termination date while the HRIS sync is off" do
      @tenant.hris_config.sync_enabled = false
      @tenant.save!

      record

      assert_equal Date.new(2025, 6, 30), person.left_on
      assert_nil person.upcoming_leaving
    end

    should "hold no termination date for someone recorded as Espalia's" do
      as_tenant do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        OrgGraph::PeopleCutover::RECORDED_FACTS.each { structure.set_fact_provider(it, "espalia", effective_on: @today) }
      end

      record

      assert_equal Date.new(2025, 6, 30), person.left_on
      assert_nil person.upcoming_leaving
    end
  end

  context "a sync first recording a leaver" do
    should "keep the row's date and hold the later termination date under the sync's account" do
      sync(left_on: Date.new(2025, 6, 30), left_on_source: "row_updated", upcoming_left_on: @terminates)

      assert_equal Date.new(2025, 6, 30), person.left_on
      assert_equal [ @terminates, "account" ], [ person.upcoming_leaving[:left_on], held_digest ]
    end

    should "hold a termination date before the start it records, as it moves the leaving later" do
      sync(started_on: @today + 60, upcoming_left_on: @terminates)

      assert_equal [ @today, @terminates ], [ person.left_on, person.upcoming_leaving[:left_on] ]
      assert_equal :applied, apply(@terminates, connection: Tenant::HrisConnection.new(digest: "account", legacy_digest: nil))
      assert_equal @terminates, person.left_on
    end
  end
end
