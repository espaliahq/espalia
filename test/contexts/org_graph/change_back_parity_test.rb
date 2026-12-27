# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# Every kind of change a page offers to change back, accepted and refused: the
# page's answer must be the write's. Region came from HiBob until 10 December.
class OrgGraph::ChangeBackParityTest < ActiveSupport::TestCase
  include RebuildLock

  setup do
    travel_to Date.new(2026, 12, 31)
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @system = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    tenant_user = create(:tenant_user, tenant: @tenant, role: :admin)
    @actor = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: nil)
    @admin = OrgGraph::StructureCommandHandler.new(actor: @actor)
    @people = OrgGraph::CommandHandler.new(actor: @actor)
    @region, @tribe, @team, @group = Array.new(4) { SecureRandom.uuid_v7 }
    @system.add_level(@region, "Region", effective_on: "2026-12-01")
    @system.add_level(@tribe, "Tribe", parent_ids: [], top: true, effective_on: "2026-12-01")
    @system.add_level(@team, "Team", parent_ids: [ @tribe ], top: false, effective_on: "2026-12-01")
    @system.set_level_provider(@region, "hibob", field: "work.region", effective_on: "2026-12-01")
    @system.hand_back_level(@region, effective_on: "2026-12-10")
    @system.set_kind_parents(@region, parent_ids: [ @tribe ], top: true, effective_on: "2026-12-10")
    @commerce = create_unit("Commerce", @tribe)
    @core = create_unit("Core", @tribe)
    @payments = create_unit("Payments", @team, parent_id: @commerce)
    @ada = create(:person, tenant: @tenant).id
    @people.record_person(@ada, provider: "espalia", effective_on: "2026-12-01", employment_status: "employed")
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  KINDS = {
    "a membership set" => {
      change: -> { @people.set_membership(@ada, @payments, provider: "espalia", effective_on: "2026-12-12") },
      spoil: -> { @admin.retire_unit(@payments, effective_on: "2026-12-20") }
    },
    "a membership ended" => {
      before: -> { @people.set_membership(@ada, @payments, provider: "espalia", effective_on: "2026-12-12") },
      change: -> { @people.end_membership(@ada, @payments, provider: "espalia", effective_on: "2026-12-14") },
      spoil: -> { @people.set_membership(@ada, @payments, provider: "espalia", effective_on: "2026-12-20") }
    },
    "a membership moved" => {
      before: -> { @people.set_membership(@ada, @payments, provider: "espalia", effective_on: "2026-12-12") },
      change: -> { @people.move_membership(@ada, @payments, @core, effective_on: "2026-12-14") },
      spoil: -> { @admin.retire_unit(@payments, effective_on: "2026-12-20") }
    },
    "a rename" => {
      change: -> { @admin.rename_unit(@payments, "Payments Core", effective_on: "2026-12-14") },
      spoil: -> { @admin.rename_unit(@payments, "Ledger", effective_on: "2026-12-20") }
    },
    "a move" => {
      change: -> { @admin.move_unit(@payments, @core, effective_on: "2026-12-14") },
      spoil: -> { @admin.retire_unit(@commerce, effective_on: "2026-12-20") }
    },
    "a type change" => {
      before: -> { @basket = create_unit("Basket", @region, on: "2026-12-12", parent_id: @commerce) },
      change: -> { @admin.change_unit_kind(@basket, @team, effective_on: "2026-12-14") },
      spoil: -> { supplied_again }
    },
    "an owner added" => {
      change: -> { @admin.add_unit_owner(@payments, @ada, effective_on: "2026-12-14") },
      spoil: -> { @admin.retire_unit(@payments, effective_on: "2026-12-20") }
    },
    "an owner removed" => {
      before: -> { @admin.add_unit_owner(@payments, @ada, effective_on: "2026-12-12") },
      change: -> { @admin.remove_unit_owner(@payments, @ada, effective_on: "2026-12-14") },
      spoil: -> { @admin.retire_unit(@payments, effective_on: "2026-12-20") }
    },
    "a creation" => {
      change: -> { @basket = create_unit("Basket", @team, on: "2026-12-14", parent_id: @commerce) },
      spoil: -> { @people.set_membership(@ada, @basket, provider: "espalia", effective_on: "2026-12-20") }
    },
    "a declaration" => {
      before: -> { @basket = create_unit("Basket", @region, on: "2026-12-12", parent_id: @commerce) },
      change: -> { declare(conversion: { @region => @group, @team => @group }) },
      spoil: -> { supplied_again }
    },
    "a withdrawal" => {
      before: -> { declare(conversion: { @team => @group }, on: "2026-12-12") },
      change: -> { @admin.withdraw_structure(@commerce, conversion: { @group => @team }, effective_on: "2026-12-14") },
      spoil: lambda {
        cluster = SecureRandom.uuid_v7
        @admin.declare_structure(@commerce, levels: [ { level_id: cluster, name: "Cluster", parent_level_ids: [], top: true } ],
                                            conversion: { @team => cluster }, effective_on: "2026-12-20")
      }
    },
    "a move between structures" => {
      before: lambda {
        declare(conversion: { @team => @group }, on: "2026-12-11")
        @basket = create_unit("Basket", @region, on: "2026-12-12")
      },
      change: -> { @admin.move_unit(@basket, @commerce, conversion: { @region => @group }, effective_on: "2026-12-14") },
      spoil: -> { supplied_again }
    },
    "a held move" => {
      before: lambda {
        declare(conversion: { @team => @group }, on: "2026-12-11")
        @admin.withdraw_structure(@commerce, conversion: { @group => @team }, effective_on: "2026-12-16")
        @ledger = create_unit("Ledger", @team, on: "2026-12-12", parent_id: @core)
      },
      change: lambda {
        @admin.move_unit(@ledger, @commerce, conversion: { @team => @group }, withdrawn_conversion: { @team => @region },
                                             effective_on: "2026-12-14")
      },
      spoil: -> { @admin.retire_unit(@core, effective_on: "2026-12-20") }
    },
    "a retirement" => {
      before: -> { @people.set_membership(@ada, @payments, provider: "espalia", effective_on: "2026-12-12") },
      change: -> { @admin.retire_unit(@payments, effective_on: "2026-12-14") },
      spoil: -> { @admin.retire_unit(@commerce, effective_on: "2026-12-20") }
    }
  }.freeze

  KINDS.each do |kind, steps|
    should "answer the page as the write does for #{kind} it can change back" do
      instance_exec(&steps[:before]) if steps[:before]
      cause_id = caused { instance_exec(&steps[:change]) }

      assert_nil asking_stores_nothing { change_back.group_refusal(cause_id) }
      assert_nothing_raised { change_back.change_back_group(cause_id) }
    end

    should "answer the page as the write does for #{kind} it can't change back" do
      instance_exec(&steps[:before]) if steps[:before]
      cause_id = caused { instance_exec(&steps[:change]) }
      instance_exec(&steps[:spoil])

      refused = asking_stores_nothing { change_back.group_refusal(cause_id) }

      assert refused, "the page offered the change back"
      assert_equal refused, assert_raises(RuntimeError) { change_back.change_back_group(cause_id) }.message
    end
  end

  should "answer the page as the write does for one entry" do
    @basket = create_unit("Basket", @region, on: "2026-12-12", parent_id: @commerce)
    cause_id = caused { @admin.change_unit_kind(@basket, @team, effective_on: "2026-12-14") }
    entry = OrgUnitActivity.find_by!(cause_id:, event_type: "UnitKindChanged")

    assert_nil change_back.refusal(entry)
    assert_nothing_raised { change_back.change_back(entry) }
    assert_equal @region, OrgUnit.find(@basket).level_id
  end

  should "give one entry of a structure's change the write's reason" do
    @basket = create_unit("Basket", @region, on: "2026-12-12", parent_id: @commerce)
    cause_id = caused { declare(conversion: { @region => @group, @team => @group }) }
    supplied_again
    entry = OrgUnitActivity.where(cause_id:, unit_id: @basket).order(:position).last

    assert_equal change_back.refusal(entry), assert_raises(RuntimeError) { change_back.change_back(entry) }.message
  end

  should "refuse a type that no longer exists as a refusal, on the page and the write" do
    squad = SecureRandom.uuid_v7
    @system.add_level(squad, "Squad", parent_ids: [ @tribe ], top: false, effective_on: "2026-12-11")
    @basket = create_unit("Basket", squad, on: "2026-12-12", parent_id: @commerce)
    cause_id = caused { @admin.change_unit_kind(@basket, @team, effective_on: "2026-12-14") }
    @system.remove_level(squad, effective_on: "2026-12-20")

    refused = change_back.group_refusal(cause_id)

    assert refused, "the page offered the change back"
    assert_equal refused, assert_raises(RuntimeError) { change_back.change_back_group(cause_id) }.message
  end

  should "refuse a move between structures while the history is rebuilt, on the page and the write" do
    declare(conversion: { @team => @group }, on: "2026-12-11")
    @basket = create_unit("Basket", @region, on: "2026-12-12")
    cause_id = caused { @admin.move_unit(@basket, @commerce, conversion: { @region => @group }, effective_on: "2026-12-14") }
    rebuilding = ProjectionVersion::Rebuilding.new.message

    while_rebuilding(@tenant, OrgGraph::Projections::History) do
      assert_equal rebuilding, change_back.group_refusal(cause_id)
      assert_raises(ProjectionVersion::Rebuilding, match: rebuilding) { change_back.change_back_group(cause_id) }
    end
  end

  private

  def change_back = OrgGraph::ChangeBackHandler.new(actor: @actor)

  def asking_stores_nothing
    stored = -> { [ Rails.configuration.event_store.read.count, structure_version, OrgUnitActivity.count ] }
    before = stored.call
    answer = yield
    assert_equal before, stored.call, "asking the page stored something"
    answer
  end

  def structure_version = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream).count

  def caused
    known = OrgUnitActivity.pluck(:id)
    yield
    OrgUnitActivity.where.not(id: known).order(:position).last.cause_id
  end

  def declare(conversion:, on: "2026-12-14")
    @admin.declare_structure(@commerce, levels: [ { level_id: @group, name: "Group", parent_level_ids: [], top: true } ],
                                        conversion:, effective_on: on)
  end

  # HiBob supplies Region again from the 20th to the 25th.
  def supplied_again
    @system.set_kind_parents(@region, parent_ids: [], top: true, effective_on: "2026-12-20")
    @system.set_level_provider(@region, "hibob", field: "work.region", effective_on: "2026-12-20")
    @system.hand_back_level(@region, effective_on: "2026-12-25")
    @system.set_kind_parents(@region, parent_ids: [ @tribe ], top: true, effective_on: "2026-12-25")
  end

  def create_unit(name, level_id, on: "2026-12-01", **options)
    SecureRandom.uuid_v7.tap { @system.create_unit(it, name, level_id:, effective_on: on, **options) }
  end
end
