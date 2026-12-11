# frozen_string_literal: true

require "test_helper"

# The unit drawer's writes (#124), one Operation per change, so MCP makes the
# same changes through the same commands.
class Operations::OrgGraph::UnitWritesTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @owner = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant, name: "Gil Ostrom"))
      @member = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .add_unit_owner(@org[:checkout], @owner.person.id, effective_on: "2026-01-05")
    end
  end

  def call(operation, as: @admin, **params)
    ActsAsTenant.with_tenant(@tenant) do
      context = AuthorizationContext.new(user: as.user, tenant_user: as, person: as.person)
      operation.call(context: context, params: params)
    end
  end

  def unit(key) = ActsAsTenant.with_tenant(@tenant) { OrgUnit.find(@org[key]) }

  def membership(person, key)
    ActsAsTenant.with_tenant(@tenant) { OrgMembership.find_by(person_id: @org[person].id, unit_id: @org[key]) }
  end

  # Callers with no membership here, though each holds a right that would pass the Units view.
  def outsiders
    editor = AuthorizationContext.new(user: create(:user), tenant_user: nil, person: nil)
    editor.define_singleton_method(:org_graph_editor?) { true }
    [ AuthorizationContext.new(user: create(:user, global_admin: true), tenant_user: nil, person: nil), editor ]
  end

  # A live id, a retired one and one that names nothing.
  def unit_ids_of_each_kind
    ActsAsTenant.with_tenant(@tenant) do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .retire_unit(@org[:payments], effective_on: Date.current.iso8601)
    end
    [ @org[:platform], @org[:payments], SecureRandom.uuid_v7 ]
  end

  context "RenameUnit" do
    should "refuse someone who isn't a member of the tenant, as before, whatever right their context claims" do
      outsiders.each do |outsider|
        error = assert_raises(Pundit::NotAuthorizedError) do
          ActsAsTenant.with_tenant(@tenant) do
            Operations::OrgGraph::RenameUnit.call(context: outsider, params: { unit_id: @org[:platform], name: "Mine" })
          end
        end
        assert_equal :show?, error.query
      end
      assert_equal "Platform", unit(:platform).name
    end

    should "refuse a member who can't open the Units view alike for a live, a retired and an unknown unit" do
      messages = unit_ids_of_each_kind.map do |unit_id|
        assert_raises(OrgGraph::Authorization::Refused) { call(Operations::OrgGraph::RenameUnit, as: @member, unit_id:, name: "Mine") }.message
      end

      assert_equal [ OrgGraph::Authorization::UNITS_REFUSAL ], messages.uniq
    end

    should "rename a unit from the day given, with the caller as actor" do
      result = call(Operations::OrgGraph::RenameUnit, unit_id: @org[:platform], name: " Core Platform ",
                                                      effective_on: "2026-11-01")

      assert_equal({ unit_id: @org[:platform], name: "Core Platform", effective_on: "2026-11-01" }, result)
      assert_equal "Core Platform", unit(:platform).name
      event = Rails.configuration.event_store.read.of_type(OrgGraph::Events::UnitRenamed).last
      assert_equal @admin.person.id, event.data[:renamed_by_id]
    end

    should "default the effective date to today" do
      assert_equal Date.current.iso8601,
                   call(Operations::OrgGraph::RenameUnit, unit_id: @org[:platform], name: "Core")[:effective_on]
    end

    should "let an owner rename their unit and the units beneath it" do
      call(Operations::OrgGraph::RenameUnit, as: @owner, unit_id: @org[:payments], name: "Payments & Billing")

      assert_equal "Payments & Billing", unit(:payments).name
    end

    should "refuse someone else, saying who may" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::RenameUnit, as: @owner, unit_id: @org[:platform], name: "Mine now")
      end

      assert_match(/Only a tenant admin, an Org Graph editor or an owner of Platform/, error.message)
      assert_equal "Platform", unit(:platform).name
    end

    should "refuse a unit the HRIS supplies, naming it" do
      error = assert_raises(RuntimeError) do
        call(Operations::OrgGraph::RenameUnit, unit_id: @org[:engineering], name: "Eng")
      end

      assert_match(/hibob/i, error.message)
      assert_equal "Engineering", unit(:engineering).name
    end

    should "refuse a malformed date or an unknown unit as bad parameters" do
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::RenameUnit, unit_id: @org[:platform], name: "Core", effective_on: "13/11/2026")
      end
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::RenameUnit, unit_id: SecureRandom.uuid_v7, name: "Core")
      end
    end
  end

  context "MoveUnit" do
    context "where the unit types state where each may sit" do
      setup do
        @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        ActsAsTenant.with_tenant(@tenant) do
          @structure.set_kind_parents(@org[:squad], parent_ids: [ @org[:team] ], top: false, effective_on: "2026-01-05")
        end
      end

      should "refuse a parent of a type the unit's type doesn't list, naming both" do
        error = assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments], parent_id: @org[:engineering])
        end

        assert_equal "Squad can't sit under Department", error.message
        assert_equal @org[:checkout], unit(:payments).parent_id
      end

      should "refuse the top to a type that may not sit there" do
        error = assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments]) }

        assert_equal "Squad can't sit at the top", error.message
        assert_equal @org[:checkout], unit(:payments).parent_id
      end

      should "leave an error that isn't a refusal as a bug, not a message for the caller" do
        broken = Object.new
        def broken.move_unit(*, **) = raise(FrozenError, "can't modify frozen Hash")

        OrgGraph::StructureCommandHandler.stub(:new, broken) do
          assert_raises(FrozenError) { call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments], parent_id: @org[:platform]) }
        end
      end

      should "name the HRIS and the unit when the HRIS supplies the unit" do
        error = assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::MoveUnit, unit_id: @org[:engineering], parent_id: @org[:platform])
        end

        assert_equal "HiBob supplies Engineering; change it there", error.message
      end

      should "name the HRIS and the unit when a move with a conversion meets a unit the HRIS supplies" do
        error = assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::MoveUnit, unit_id: @org[:engineering], parent_id: @org[:platform],
                                               conversion: { @org[:department] => @org[:team] })
        end

        assert_equal "HiBob supplies Engineering; change it there", error.message
      end

      should "check the caller's rights before saying the HRIS supplies the unit" do
        assert_raises(OrgGraph::Authorization::Refused) do
          call(Operations::OrgGraph::MoveUnit, as: @owner, unit_id: @org[:engineering], parent_id: @org[:checkout])
        end
      end

      should "name a parent retired under the lock as a move between structures does" do
        late = Object.new
        def late.move_unit(*, **)
          raise OrgGraph::StructureAggregate::UnitUnavailable.new("Parent unit is retired", role: :parent, retired_name: "Platform")
        end

        OrgGraph::StructureCommandHandler.stub(:new, late) do
          error = assert_raises(Operations::Base::ParameterError) do
            call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments], parent_id: @org[:platform])
          end
          assert_equal "Platform is retired", error.message
        end
      end

      should "nest a unit under its own type once the type lists itself" do
        ledger = SecureRandom.uuid_v7
        ActsAsTenant.with_tenant(@tenant) do
          @structure.create_unit(ledger, "Ledger", level_id: @org[:squad], parent_id: @org[:platform], effective_on: "2026-01-05")
        end
        error = assert_raises(Operations::Base::ParameterError) { call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments], parent_id: ledger) }
        assert_equal "Squad can't sit under Squad", error.message

        ActsAsTenant.with_tenant(@tenant) do
          @structure.set_kind_parents(@org[:squad], parent_ids: [ @org[:team], @org[:squad] ], top: false, effective_on: "2026-01-05")
        end
        call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments], parent_id: ledger)

        assert_equal ledger, unit(:payments).parent_id
      end
    end

    should "move a unit beneath another" do
      call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments], parent_id: @org[:platform])

      assert_equal @org[:platform], unit(:payments).parent_id
    end

    should "refuse an owner moving their unit somewhere they don't own" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::MoveUnit, as: @owner, unit_id: @org[:payments], parent_id: @org[:platform])
      end

      assert_match(/can place a unit beneath Platform/, error.message)
      assert_equal @org[:checkout], unit(:payments).parent_id
    end

    should "return the date it wrote when the tenant's day turns over mid-call" do
      days = %w[2026-11-17 2026-11-18].map { Date.iso8601(it) }
      result = Tenant.stub(:today, -> { days.shift || Date.new(2026, 11, 18) }) do
        call(Operations::OrgGraph::MoveUnit, unit_id: @org[:payments], parent_id: @org[:platform])
      end

      written = Rails.configuration.event_store.read.of_type(OrgGraph::Events::UnitMoved).last.data[:effective_on]
      assert_equal written, result[:effective_on]
    end
  end

  context "ChangeUnitKind" do
    setup do
      @pods = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .add_level(@pods, "Pod", parent_ids: [ @org[:team] ], top: false, effective_on: "2026-01-01")
      end
    end

    should "change a unit's type, saying what it was" do
      result = call(Operations::OrgGraph::ChangeUnitKind, unit_id: @org[:payments], level_id: @pods, effective_on: "2026-11-01")

      assert_equal({ unit_id: @org[:payments], level_id: @pods, previous_level_id: @org[:squad], effective_on: "2026-11-01" }, result)
      assert_equal @pods, unit(:payments).level_id
      assert_equal @admin.person.id, Rails.configuration.event_store.read.of_type(OrgGraph::Events::UnitKindChanged).last.data[:kind_changed_by_id]
    end

    should "date a change with no date on the tenant's today, behind UTC's" do
      @tenant.update!(time_zone: "America/Los_Angeles")
      travel_to Time.utc(2026, 11, 18, 5) do
        result = call(Operations::OrgGraph::ChangeUnitKind, unit_id: @org[:payments], level_id: @pods)

        assert_equal "2026-11-17", result[:effective_on]
      end
    end

    should "return the date it wrote when the tenant's day turns over mid-call" do
      days = %w[2026-11-17 2026-11-18].map { Date.iso8601(it) }
      result = Tenant.stub(:today, -> { days.shift || Date.new(2026, 11, 18) }) do
        call(Operations::OrgGraph::ChangeUnitKind, unit_id: @org[:payments], level_id: @pods)
      end

      written = Rails.configuration.event_store.read.of_type(OrgGraph::Events::UnitKindChanged).last.data[:effective_on]
      assert_equal written, result[:effective_on]
    end

    should "refuse an owner of the unit's parent, who may still move it" do
      error = assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::ChangeUnitKind, as: @owner, unit_id: @org[:payments], level_id: @pods)
      end

      assert_equal "Only a tenant admin or an Org Graph editor can change Payments's type", error.message
      assert_equal @org[:squad], unit(:payments).level_id
    end

    should "refuse a type id that isn't a UUID, and a type the taxonomy doesn't hold" do
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::ChangeUnitKind, unit_id: @org[:payments], level_id: "pod")
      end
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::ChangeUnitKind, unit_id: @org[:payments], level_id: SecureRandom.uuid_v7)
      end
      assert_equal "That unit type doesn't exist", error.message
    end
  end

  context "owners" do
    should "add and remove an owner" do
      call(Operations::OrgGraph::AddUnitOwner, unit_id: @org[:platform], person_id: @org[:ada].id)
      assert_includes unit(:platform).own_owners, @org[:ada]

      call(Operations::OrgGraph::RemoveUnitOwner, unit_id: @org[:platform], person_id: @org[:ada].id)
      assert_not_includes unit(:platform).own_owners, @org[:ada]
    end

    should "take owners on a unit the HRIS supplies" do
      call(Operations::OrgGraph::AddUnitOwner, unit_id: @org[:engineering], person_id: @org[:ada].id)

      assert_includes unit(:engineering).own_owners, @org[:ada]
    end

    should "refuse a member who owns nothing" do
      assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::AddUnitOwner, as: @member, unit_id: @org[:platform], person_id: @member.person.id)
      end
    end

    should "refuse naming someone who has left" do
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::AddUnitOwner, unit_id: @org[:platform], person_id: @org[:faye].id)
      end
    end
  end

  context "members" do
    should "refuse a member who can't open the Units view alike for a live, a retired and an unknown unit" do
      messages = unit_ids_of_each_kind.map do |unit_id|
        assert_raises(OrgGraph::Authorization::Refused) do
          call(Operations::OrgGraph::AddMember, as: @member, unit_id:, person_id: @org[:ezra].id)
        end.message
      end

      assert_equal [ OrgGraph::Authorization::UNITS_REFUSAL ], messages.uniq
    end

    should "add a person with a role and allocation" do
      call(Operations::OrgGraph::AddMember, unit_id: @org[:platform], person_id: @org[:ezra].id,
                                            role: "Analyst", allocation: 0.4, effective_on: "2026-11-02")

      added = membership(:ezra, :platform)
      assert_equal [ "Analyst", 0.4, "espalia" ], [ added.role, added.allocation.to_f, added.provider ]
    end

    should "refuse someone already in the unit, keeping their terms" do
      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::AddMember, unit_id: @org[:checkout], person_id: @org[:brook].id)
      end

      assert_equal "Brook Tamsin is already in Checkout", error.message
      assert_equal "Tech lead", membership(:brook, :checkout).role
    end

    should "refuse an allocation outside (0, 1]" do
      assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::AddMember, unit_id: @org[:platform], person_id: @org[:ezra].id, allocation: 1.5)
      end
    end

    context "from someone who is neither an admin nor an editor" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          @manager = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant, name: "Mo Hart"))
          [ :ezra, :brook ].each { @org[it].update!(manager: @manager.person) }
        end
      end

      should "refuse an allocation from Checkout's owner and from Ezra's manager, adding no one" do
        [ [ @owner, :checkout ], [ @manager, :platform ] ].each do |caller, key|
          error = assert_raises(Operations::Base::ParameterError) do
            call(Operations::OrgGraph::AddMember, as: caller, unit_id: @org[key], person_id: @org[:ezra].id, allocation: 0.5)
          end

          assert_equal "Only a tenant admin or an Org Graph editor may set an allocation", error.message
          assert_nil membership(:ezra, key)
        end
      end

      should "add people without an allocation for Checkout's owner and for Ezra's manager" do
        call(Operations::OrgGraph::AddMember, as: @owner, unit_id: @org[:checkout], person_id: @org[:ezra].id, role: "Analyst")
        call(Operations::OrgGraph::AddMember, as: @manager, unit_id: @org[:platform], person_id: @org[:ezra].id)

        assert_equal [ "Analyst", nil ], [ membership(:ezra, :checkout).role, membership(:ezra, :checkout).allocation ]
        assert_nil membership(:ezra, :platform).allocation
      end

      should "let an Org Graph editor who isn't an admin set one" do
        editor = ActsAsTenant.with_tenant(@tenant) do
          create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant))
        end
        call(Operations::OrgGraph::AddMember, as: editor, unit_id: @org[:platform], person_id: @org[:ezra].id, allocation: 0.5)

        assert_equal 0.5, membership(:ezra, :platform).allocation.to_f
      end

      should "refuse their manager a move or an end for a report who has left or was forgotten" do
        ActsAsTenant.with_tenant(@tenant) do
          @org[:brook].update!(status: "inactive")
          @org[:cyril].update!(manager: @manager.person)
          @org[:cyril].update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
        end
        count = Rails.configuration.event_store.read.count

        [ :brook, :cyril ].each do |person|
          errors = [
            assert_raises(OrgGraph::Authorization::Refused) do
              call(Operations::OrgGraph::MoveMember, as: @manager, person_id: @org[person].id, from_unit_id: @org[:checkout],
                                                     unit_id: @org[:payments])
            end,
            assert_raises(OrgGraph::Authorization::Refused) do
              call(Operations::OrgGraph::RemoveMember, as: @manager, person_id: @org[person].id, unit_id: @org[:checkout])
            end
          ]
          whose = person == :cyril ? "their" : "that person's"
          errors.each do |error|
            assert error.message.start_with?("Only a tenant admin, an Org Graph editor, #{whose} manager chain while they're active ")
            assert_not_includes error.message, Person::FORMER_MEMBER
          end
          assert membership(person, :checkout)
        end
        assert_equal count, Rails.configuration.event_store.read.count
      end

      should "still let an admin and an editor move or end those memberships" do
        editor = ActsAsTenant.with_tenant(@tenant) do
          @org[:brook].update!(status: "inactive")
          @org[:cyril].update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil)
          create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant))
        end

        call(Operations::OrgGraph::MoveMember, person_id: @org[:brook].id, from_unit_id: @org[:checkout], unit_id: @org[:payments])
        call(Operations::OrgGraph::RemoveMember, as: editor, person_id: @org[:cyril].id, unit_id: @org[:checkout])

        assert membership(:brook, :payments)
        assert_nil membership(:cyril, :checkout)
      end

      should "let a manager place an active report beneath a manager who has left" do
        ActsAsTenant.with_tenant(@tenant) do
          middle = create(:person, tenant: @tenant, manager: @manager.person, status: "inactive")
          @org[:dot].update!(manager: middle)
        end

        call(Operations::OrgGraph::AddMember, as: @manager, unit_id: @org[:platform], person_id: @org[:dot].id)

        assert membership(:dot, :platform)
      end

      should "keep a member's allocation and role when their manager moves them" do
        call(Operations::OrgGraph::MoveMember, as: @manager, person_id: @org[:brook].id, from_unit_id: @org[:checkout],
                                               unit_id: @org[:payments])

        moved = membership(:brook, :payments)
        assert_equal [ 0.5, "Tech lead" ], [ moved.allocation.to_f, moved.role ]
      end
    end

    should "move a member, keeping their terms" do
      call(Operations::OrgGraph::MoveMember, person_id: @org[:dot].id, from_unit_id: @org[:payments],
                                             unit_id: @org[:platform])

      assert_nil membership(:dot, :payments)
      assert_equal 1, membership(:dot, :platform).allocation
    end

    should "refuse moving a membership the HRIS supplies, even between its own units" do
      design = SecureRandom.uuid_v7
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .create_unit(design, "Design", level_id: @org[:department], provider: "hibob",
                                                                        external_ref: "dept-200", effective_on: "2026-01-01")
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .set_membership(@org[:ada].id, @org[:engineering], provider: "hibob", effective_on: "2026-01-05")
      end

      error = assert_raises(Operations::Base::ParameterError) do
        call(Operations::OrgGraph::MoveMember, person_id: @org[:ada].id, from_unit_id: @org[:engineering], unit_id: design)
      end
      assert_equal "HiBob supplies Ada Quill's place in Engineering; move it there", error.message
      assert membership(:ada, :engineering)
    end

    context "while a Members rebuild has emptied the member list" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                  .set_membership(@org[:ada].id, @org[:engineering], provider: "hibob", effective_on: "2026-01-05")
        end
        OrgGraph::Projections::Members.reset!(tenant: @tenant)
      end

      should "still refuse moving a membership the HRIS supplies" do
        error = assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::MoveMember, person_id: @org[:ada].id, from_unit_id: @org[:engineering],
                                                 unit_id: @org[:platform])
        end

        assert_equal "HiBob supplies Ada Quill's place in Engineering; move it there", error.message
      end

      should "refuse moving someone out of a unit they aren't in" do
        error = assert_raises(Operations::Base::ParameterError) do
          call(Operations::OrgGraph::MoveMember, person_id: @org[:ezra].id, from_unit_id: @org[:payments],
                                                 unit_id: @org[:platform])
        end

        assert_equal "Ezra Pell isn't in Payments", error.message
      end

      should "still refuse someone already in the unit, keeping their terms" do
        assert_raises(Operations::Base::ParameterError, match: "Brook Tamsin is already in Checkout") do
          call(Operations::OrgGraph::AddMember, unit_id: @org[:checkout], person_id: @org[:brook].id)
        end

        stream = ActsAsTenant.with_tenant(@tenant) { EventStreamNaming.person_stream(@org[:brook].id) }
        sets = Rails.configuration.event_store.read.stream(stream).of_type(OrgGraph::Events::MembershipSet).to_a
        assert_equal 1, sets.count { it.data[:unit_id] == @org[:checkout] }
      end
    end

    should "remove a member" do
      call(Operations::OrgGraph::RemoveMember, person_id: @org[:cyril].id, unit_id: @org[:checkout])

      assert_nil membership(:cyril, :checkout)
    end

    should "let an owner remove someone from their unit, and refuse them elsewhere" do
      call(Operations::OrgGraph::RemoveMember, as: @owner, person_id: @org[:cyril].id, unit_id: @org[:checkout])
      assert_nil membership(:cyril, :checkout)

      error = assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::RemoveMember, as: @owner, person_id: @org[:ada].id, unit_id: @org[:platform])
      end
      assert_match(/Ada Quill's manager chain while they're active or an owner of Platform/, error.message)
    end

    should "name someone the Units view lists, though they're in no unit" do
      stranger = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }

      error = assert_raises(OrgGraph::Authorization::Refused) do
        call(Operations::OrgGraph::AddMember, as: @owner, person_id: stranger.id, unit_id: @org[:platform])
      end

      assert error.message.start_with?("Only a tenant admin, an Org Graph editor, #{stranger.name}'s manager chain ")
    end

    should "place a hand-added person in a unit the HRIS supplies, but not someone the HRIS holds" do
      call(Operations::OrgGraph::AddMember, unit_id: @org[:engineering], person_id: @org[:ezra].id)
      assert_equal "espalia", membership(:ezra, :engineering).provider

      ActsAsTenant.with_tenant(@tenant) { @org[:cyril].update!(external_id: "hb-1", hris_source: "hibob") }
      error = assert_raises(RuntimeError) do
        call(Operations::OrgGraph::AddMember, unit_id: @org[:engineering], person_id: @org[:cyril].id)
      end
      assert_match(/hibob supplies this unit/, error.message)
    end
  end
end
