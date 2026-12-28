# frozen_string_literal: true

require "test_helper"

class OrgGraph::SyncHandlers::UnwrittenLeavingClearTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @ada, @grace = [ "hb-1", "hb-2" ].map { create(:person, tenant: @tenant, hris_source: "hibob", external_id: it) }
    OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
    [ @ada, @grace ].each do |person|
      sync(person, "2026-11-01", "employed", started_on: "2025-06-01")
      unwritten(person)
    end
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "take a person off when a sync records them leaving" do
    sync(@ada, "2026-11-02", "left", left_on: "2026-11-02")

    assert_equal [ @grace.id ], unwritten_ids
  end

  should "lock the tenant's hold before it takes a person off, as a sync does before it records them" do
    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| statements << payload[:sql] }
    @handler.record_absence(@ada.id, provider: "hibob", effective_on: "2026-11-02")
    ActiveSupport::Notifications.unsubscribe(subscriber)

    lock = statements.index { it.include?("\"hris_sync_issues\"") && it.include?("FOR UPDATE") }
    delete = statements.index { it.start_with?("DELETE FROM \"hris_sync_issues\"") }
    assert lock, "locks the hold"
    assert_operator lock, :<, delete
  end

  should "take a person off when a sync no longer returns them" do
    @handler.record_absence(@ada.id, provider: "hibob", effective_on: "2026-11-02")

    assert_equal [ @grace.id ], unwritten_ids
  end

  should "take a person off when their upcoming leaving date arrives" do
    sync(@ada, "2026-11-02", "left", left_on: "2026-11-10")
    unwritten(@ada)

    assert_equal :applied, @handler.apply_upcoming_leaving(@ada.id, today: Date.new(2026, 11, 10))
    assert_equal [ @grace.id ], unwritten_ids
  end

  should "take a person off when someone first recorded as left is recorded" do
    newcomer = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-3")
    unwritten(newcomer)

    sync(newcomer, "2026-11-02", "left", started_on: "2025-06-01", left_on: "2026-10-31")

    assert_equal [ @ada.id, @grace.id ].sort, unwritten_ids
  end

  should "take the row off inside the leaving's transaction, and keep it when that rolls back" do
    ActiveRecord::Base.transaction do
      @handler.record_absence(@ada.id, provider: "hibob", effective_on: "2026-11-02")
      assert_equal [ @grace.id ], unwritten_ids
      raise ActiveRecord::Rollback
    end

    assert_equal [ @ada.id, @grace.id ].sort, unwritten_ids
  end

  should "keep the row when a sync records someone still employed" do
    assert_difference -> { stream(@ada).count }, 1 do
      sync(@ada, "2026-11-02", "employed", started_on: "2025-07-01")
    end

    assert_equal [ @ada.id, @grace.id ].sort, unwritten_ids
  end

  should "leave another organisation's row alone" do
    other = create(:tenant)
    other_row = ActsAsTenant.with_tenant(other) { unwritten(create(:person, tenant: other)) }
    other_row.update_column(:person_id, @ada.id)

    @handler.record_absence(@ada.id, provider: "hibob", effective_on: "2026-11-02")

    assert ActsAsTenant.with_tenant(other) { HrisSyncIssue.exists?(other_row.id) }
  end

  should "write the leaving when there is no row to take off" do
    HrisSyncIssue.where(person_id: @ada.id).delete_all

    assert_difference -> { stream(@ada).count }, 1 do
      @handler.record_absence(@ada.id, provider: "hibob", effective_on: "2026-11-02")
    end
  end

  private

  def sync(person, on, status, **dates)
    @handler.sync_person(person.id, provider: "hibob", effective_on: on, employment_status: status, **dates)
  end

  def unwritten(person)
    create(:hris_sync_issue, kind: "leaving_unwritten", unit_id: nil, person_id: person.id)
  end

  def unwritten_ids = HrisSyncIssue.where(kind: "leaving_unwritten").pluck(:person_id).sort

  def stream(person) = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).to_a
end
