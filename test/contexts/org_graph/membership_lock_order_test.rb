# frozen_string_literal: true

require "test_helper"

# Every write to a person's facts or memberships shares the structure's lock
# before it takes the person's, the order a retire takes them in, so the two
# wait on each other and never deadlock. MembershipRetireLockingTest races
# them on two connections.
class OrgGraph::MembershipLockOrderTest < ActiveSupport::TestCase
  include OrgGraphFixture

  SYSTEM = OrgGraph::Authorization::SYSTEM
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze
  LOCK_SQL = /SELECT (pg_advisory_xact_lock(?:_shared)?)\(hashtextextended\('([^']+)', 0\)\)/

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    as_tenant do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @structure_stream = EventStreamNaming.org_structure_stream
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)
  def people = OrgGraph::CommandHandler.new(actor: SYSTEM)
  def structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)

  def call(operation, **params)
    context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
    operation.call(context:, params:)
  end

  def holds_membership?(person, unit_id) = OrgGraph::Repository.new.load_person(@org[person].id).membership_provider(unit_id).present?

  def membership_writes
    { "set a membership" => -> { people.set_membership(@org[:ezra].id, @org[:platform], **ESPALIA) },
      "move a membership" => -> { people.move_membership(@org[:dot].id, @org[:payments], @org[:platform], effective_on: "2026-02-01") },
      "end a membership" => -> { people.end_membership(@org[:ada].id, @org[:platform], **ESPALIA) },
      "confirm a membership" => lambda {
        people.confirm_fact(@org[:ada].id, "membership", unit_id: @org[:platform], confirmed_by_id: @admin.person.id, effective_on: "2026-02-01")
      },
      "end every membership" => -> { people.end_memberships(@org[:brook].id, effective_on: "2026-02-01") },
      "AddMember" => -> { call(Operations::OrgGraph::AddMember, unit_id: @org[:platform], person_id: @org[:ezra].id) },
      "MoveMember" => -> { call(Operations::OrgGraph::MoveMember, person_id: @org[:dot].id, from_unit_id: @org[:payments], unit_id: @org[:platform]) },
      "RemoveMember" => -> { call(Operations::OrgGraph::RemoveMember, unit_id: @org[:platform], person_id: @org[:ada].id) } }
  end

  def other_writes
    { "change a title" => -> { people.change_title(@org[:cyril].id, "Lead", **ESPALIA) },
      "leave, ending memberships" => -> { people.leave(@org[:dot].id, **ESPALIA) },
      "retire a unit with members" => -> { structure.retire_unit(@org[:platform], effective_on: "2026-02-01") },
      "change a membership back" => lambda {
        people.set_membership(@org[:ezra].id, @org[:platform], **ESPALIA)
        OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back(OrgUnitActivity.for_unit(@org[:platform]).first)
      },
      "change a rename back" => lambda {
        structure.rename_unit(@org[:platform], "Core", effective_on: "2026-02-01")
        OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back(OrgUnitActivity.for_unit(@org[:platform]).first)
      } }
  end

  # The advisory locks the block asks for, in order, as [:structure or
  # :person, :shared or :exclusive]. With rows: true it keeps only the Org
  # Graph's streams, and adds each person row locked for update as
  # [:person_row, :exclusive].
  def locks_taken(rows: false)
    taken = []
    recorder = lambda do |*, payload|
      sql = payload[:sql]
      if rows && sql.match?(/FROM "people".*FOR UPDATE\z/m)
        taken << [ :person_row, :exclusive ]
        next
      end
      if rows && sql.match?(/FROM "tenants".*FOR SHARE\z/m)
        taken << [ :tenant_row, :shared ]
        next
      end
      next unless (lock, stream = sql.match(LOCK_SQL)&.captures)
      next if rows && !stream.include?("/OrgStructure") && !stream.include?("/Person-")

      taken << [ stream == @structure_stream ? :structure : :person, lock.end_with?("_shared") ? :shared : :exclusive ]
    end
    ActiveSupport::Notifications.subscribed(recorder, "sql.active_record") { yield }
    taken
  end

  # A person's lock taken before the structure's, or a shared structure lock
  # raised to an exclusive one, can deadlock against a retire.
  def assert_structure_first(taken, write)
    held = nil
    taken.each do |stream, mode|
      if stream == :person
        flunk "#{write}: a person's lock before the structure's in #{taken.inspect}" if held.nil?
        next
      end
      flunk "#{write}: the structure's shared lock raised to exclusive in #{taken.inspect}" if held == :shared && mode == :exclusive
      held = :exclusive if mode == :exclusive
      held ||= :shared
    end
  end

  should "take the structure's lock, shared, before any person's for every membership write" do
    membership_writes.each do |write, command|
      taken = rolled_back { locks_taken(&command) }

      assert_equal [ :structure, :shared ], taken.first, write
      assert_structure_first(taken, write)
    end
  end

  should "never take a person's lock before the structure's, on any path that writes a person" do
    other_writes.each do |write, command|
      taken = rolled_back { locks_taken(&command) }

      assert_not_empty taken, write
      assert_structure_first(taken, write)
    end
  end

  should "take no structure lock to forget a person, as the erase has taken it first" do
    as_tenant { people.leave(@org[:faye].id, **ESPALIA) }

    taken = as_tenant { locks_taken { people.forget_person(@org[:faye].id, effective_on: "2026-02-02", reason: "retention") } }

    assert_equal [ [ :person, :exclusive ] ], taken
  end

  should "share the structure's lock, then the tenant's row, then take the person's, before an erase locks their row" do
    as_tenant { people.leave(@org[:faye].id, **ESPALIA) }
    admin = as_tenant { create(:tenant_user, tenant: @tenant, role: :admin) }
    requested_by = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)

    taken = as_tenant do
      locks_taken(rows: true) { OrgGraph::Forgetting.new(@tenant, hris: nil).forget(@org[:faye].id, requested_by:, before_due: true) }
    end

    assert_equal [ [ :structure, :shared ], [ :tenant_row, :shared ], [ :person, :exclusive ], [ :person_row, :exclusive ] ], taken.first(4)
  end

  should "refuse a membership in a unit retired after the check and before the lock" do
    { "set" => ->(handler) { handler.set_membership(@org[:ezra].id, @org[:platform], **ESPALIA) },
      "move" => ->(handler) { handler.move_membership(@org[:dot].id, @org[:payments], @org[:platform], effective_on: "2026-02-01") } }
      .each do |write, command|
        rolled_back do
          assert_raises(RuntimeError, match: "Unit is retired") { command.call(retiring_after_the_check(@org[:platform])) }
          assert_not holds_membership?(:ezra, @org[:platform]), write
          assert_not holds_membership?(:dot, @org[:platform]), write
        end
      end
  end

  private

  # A handler that retires the unit the moment its check before the lock has
  # passed, as a retire committing in the gap would.
  def retiring_after_the_check(unit_id)
    retire = -> { structure.retire_unit(unit_id, effective_on: "2026-02-01") }
    people.tap do |handler|
      retired = false
      handler.define_singleton_method(:ensure_live_unit!) do |id|
        super(id).tap do
          next if retired || id != unit_id

          retired = true
          retire.call
        end
      end
    end
  end

  # Runs the block in a savepoint it then rolls back, so each write starts
  # from the same graph.
  def rolled_back
    result = nil
    as_tenant do
      ActiveRecord::Base.transaction(requires_new: true) do
        result = yield
        raise ActiveRecord::Rollback
      end
    end
    result
  end
end
