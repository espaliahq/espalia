# frozen_string_literal: true

require "test_helper"

class OrgGraph::ChangeBackHandlerTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: SYSTEM)
    @structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @divisions, @departments, @squads = Array.new(3) { SecureRandom.uuid_v7 }
    @payments, @platform, @engineering = Array.new(3) { SecureRandom.uuid_v7 }

    travel_to Time.zone.parse("2026-02-01 09:00")
    as_tenant do
      @ada, @lead = create_list(:person, 2, tenant: @tenant)
      @structure.define_taxonomy([ { level_id: @divisions, name: "Division" }, { level_id: @departments, name: "Department" },
                                  { level_id: @squads, name: "Squad" } ],
        effective_on: "2026-01-01")
      @structure.create_unit(@engineering, "Engineering", level_id: @departments, effective_on: "2026-01-01")
      @structure.create_unit(@payments, "Payments", level_id: @squads, effective_on: "2026-01-01")
      @structure.create_unit(@platform, "Platform", level_id: @squads, effective_on: "2026-01-01")
      [ @ada, @lead ].each { |person| @handler.record_person(person.id, **ESPALIA, employment_status: "employed") }
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def latest(unit_id) = as_tenant { OrgUnitActivity.for_unit(unit_id).first }

  def change_back(entry, actor: SYSTEM, **options)
    as_tenant { OrgGraph::ChangeBackHandler.new(actor:).change_back(entry, **options) }
  end

  def membership(person, unit_id) = as_tenant { OrgMembership.find_by(person:, unit_id:) }

  def actor_for(person)
    user = create(:user)
    as_tenant { AuthorizationContext.new(user:, tenant_user: create(:tenant_user, tenant: @tenant, user:, person:), person:) }
  end

  should "end a membership it set, and keep both entries, the first marked changed back" do
    as_tenant { @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 1.0) }
    set = latest(@payments)

    travel_to Time.zone.parse("2026-02-05 10:00")
    change_back(set)

    assert_nil membership(@ada, @payments)
    undo = latest(@payments)
    assert_equal [ "MembershipEnded", set.event_id, Date.new(2026, 2, 1), Time.zone.parse("2026-02-05 10:00") ],
      [ undo.event_type, undo.changes_back_id, undo.effective_on, undo.learned_at ]
    assert_equal undo.event_id, set.reload.changed_back_by_id
    assert_equal 3, as_tenant { OrgUnitActivity.for_unit(@payments).count }
  end

  should "take effect on a date the caller names" do
    as_tenant { @structure.rename_unit(@payments, "Payments Core", effective_on: "2026-02-01") }

    change_back(latest(@payments), effective_on: "2026-03-01")

    assert_equal Date.new(2026, 3, 1), latest(@payments).effective_on
  end

  should "refuse to move back, or bring back, someone who has since left, and write nothing" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
      @handler.leave(@ada.id, **ESPALIA)
    end
    moved = as_tenant { OrgUnitActivity.for_unit(@platform).find_by!(event_type: "MembershipMoved") }
    ended = latest(@platform)

    assert_equal "MembershipEnded", ended.event_type
    assert_raises(RuntimeError, match: "A change to someone's membership of Platform on 2026-02-01 replaced this since, so it can't be changed back") { change_back(moved) }
    assert_raises(RuntimeError, match: "can't join a unit") { change_back(ended) }
    assert_nil membership(@ada, @platform)
    assert_not moved.reload.changed_back?
    assert_not ended.reload.changed_back?
  end

  should "refuse a change to a unit retired since, on the page and in the write, and write nothing" do
    as_tenant { @structure.rename_unit(@payments, "Payments Core", effective_on: "2026-02-01") }
    renamed = latest(@payments)
    as_tenant { @structure.retire_unit(@payments, effective_on: "2026-02-01") }
    refusal = "Payments Core is retired, so change its retirement back first"

    assert_equal refusal, as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).refusal(renamed) }
    assert_raises(RuntimeError, match: refusal) { change_back(renamed) }
    assert_not renamed.reload.changed_back?
    assert_equal "UnitRetired", latest(@payments).event_type
  end

  should "refuse a move back beneath a parent retired since, on the page and in the write, naming the parent" do
    as_tenant do
      @structure.move_unit(@payments, @engineering, effective_on: "2026-02-01")
      @structure.move_unit(@payments, nil, effective_on: "2026-02-01")
    end
    moved_out = latest(@payments)
    as_tenant { @structure.retire_unit(@engineering, effective_on: "2026-02-01") }
    refusal = "Engineering is retired, so change its retirement back first"

    assert_equal refusal, as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).refusal(moved_out) }
    assert_raises(RuntimeError, match: refusal) { change_back(moved_out) }
    assert_not moved_out.reload.changed_back?
    assert_nil as_tenant { OrgUnit.find(@payments) }.parent_id
  end

  should "restore a membership's earlier terms, or the membership itself once ended" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 1.0)
      @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 0.5, role: "Lead")
    end
    change_back(latest(@payments))
    assert_equal [ 1.0, nil ], [ membership(@ada, @payments).allocation, membership(@ada, @payments).role ]

    as_tenant { @handler.end_membership(@ada.id, @payments, **ESPALIA) }
    change_back(latest(@payments))
    assert_equal 1.0, membership(@ada, @payments).allocation
  end

  should "move a membership back, from either unit's entry" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
    end
    change_back(latest(@payments))
    assert membership(@ada, @payments)
    assert_nil membership(@ada, @platform)

    as_tenant { @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01") }
    change_back(latest(@platform))
    assert membership(@ada, @payments)
  end

  should "undo a rename, a unit move and an owner change" do
    as_tenant do
      @structure.rename_unit(@payments, "Payments Core", effective_on: "2026-02-01")
      @structure.move_unit(@payments, @engineering, effective_on: "2026-02-01")
      @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
    end

    3.times { change_back(as_tenant { OrgUnitActivity.for_unit(@payments).where(changed_back_by_id: nil, changes_back_id: nil).first }) }

    unit = as_tenant { OrgUnit.find(@payments) }
    assert_equal [ "Payments", nil ], [ unit.name, unit.parent_id ]
    assert_not as_tenant { OrgUnitOwner.exists?(unit_id: @payments) }
  end

  should "undo a change of type, under the same fit checks" do
    as_tenant { @structure.change_unit_kind(@payments, @departments, effective_on: "2026-02-01") }
    changed = latest(@payments)

    change_back(changed)
    assert_equal @squads, as_tenant { OrgUnit.find(@payments).level_id }
    assert_equal changed.event_id, latest(@payments).changes_back_id

    checkout = SecureRandom.uuid_v7
    as_tenant do
      @structure.change_unit_kind(@payments, @departments, effective_on: "2026-02-01")
      @structure.create_unit(checkout, "Checkout", level_id: @squads, parent_id: @payments, effective_on: "2026-02-01")
    end
    error = assert_raises(RuntimeError) { change_back(as_tenant { OrgUnitActivity.for_unit(@payments).find_by(event_type: "UnitKindChanged", changed_back_by_id: nil, changes_back_id: nil) }) }
    assert_equal "Payments can't change to Squad, as these wouldn't fit: Checkout (Squad) under Payments", error.message
  end

  should "name a removed type from its history, and refuse to change a unit back into it" do
    pod = SecureRandom.uuid_v7
    as_tenant do
      @structure.add_level(pod, "Pod", effective_on: "2026-01-10")
      @structure.change_unit_kind(@payments, pod, effective_on: "2026-01-20")
      @structure.change_unit_kind(@payments, @squads, effective_on: "2026-01-25")
      @structure.remove_level(pod, effective_on: "2026-01-25")
    end
    admin = as_tenant { actor_for(@lead).tap { it.tenant_user.update!(role: :admin) } }
    items = as_tenant { OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@payments), actor: admin).items }

    assert_equal [ "Changed its type from Pod to Squad", "Changed its type from Squad to Pod" ],
                 items.first(2).map { it.parts.sole.description }
    error = assert_raises(RuntimeError) { change_back(latest(@payments)) }
    assert_equal "That unit type doesn't exist", error.message
  end

  should "refuse to change a type back for someone who has since lost the right to change it" do
    user = create(:user)
    tenant_user = as_tenant { create(:tenant_user, tenant: @tenant, user:, person: @lead, org_graph_editor: true) }
    editor = AuthorizationContext.new(user:, tenant_user:, person: @lead)
    as_tenant { OrgGraph::StructureCommandHandler.new(actor: editor).change_unit_kind(@payments, @departments, effective_on: "2026-02-01") }
    as_tenant { tenant_user.update!(org_graph_editor: false) }

    error = assert_raises(OrgGraph::Authorization::Refused) { change_back(latest(@payments), actor: editor) }
    assert_equal "Only a tenant admin or an Org Graph editor can change Payments's type", error.message
    assert_equal @departments, as_tenant { OrgUnit.find(@payments).level_id }
  end

  should "refuse a creation the unit has changed since, a change already changed back, and one a later change overtook" do
    as_tenant { @handler.set_membership(@ada.id, @payments, **ESPALIA) }
    created = as_tenant { OrgUnitActivity.for_unit(@payments).find_by(event_type: "UnitCreated") }
    assert_raises(RuntimeError, match: "Payments has changed since it was created, so its creation can't be changed back") { change_back(created) }

    set = latest(@payments)
    as_tenant { @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 0.5) }
    assert_raises(RuntimeError, match: "A change to someone's membership of Payments on 2026-02-01 replaced this") { change_back(set) }

    overtaking = latest(@payments)
    change_back(overtaking)
    assert_raises(RuntimeError, match: "already") { change_back(overtaking.reload) }
  end

  should "refuse a move overtaken in the unit it left, even while the other unit's entry is latest" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
    end

    assert_raises(RuntimeError, match: "A change to someone's membership of Payments on 2026-02-01 replaced this") { change_back(latest(@platform)) }
  end

  should "name the change that replaced it, and give no advice a change back of it can't meet (#784)" do
    as_tenant { @structure.rename_unit(@platform, "Ledger", effective_on: "2026-01-10") }
    first = latest(@platform)
    as_tenant { @structure.rename_unit(@platform, "Hub", effective_on: "2026-01-20") }
    change_back(latest(@platform))

    assert_raises(RuntimeError, match: "Renaming Ledger on 2026-01-20 replaced this since, so it can't be changed back") do
      change_back(as_tenant { first.reload })
    end
  end

  should "send a grant to the Org Graph settings a tenant admin keeps, not change it back (#784)" do
    as_tenant do
      account = create(:tenant_user, tenant: @tenant, person: @ada)
      AccountGrants::CommandHandler.new.add(:org_graph_editor, account, added_by_id: @lead.id, effective_on: Date.new(2026, 2, 1))
    end
    grant = as_tenant { OrgUnitActivity.for_organisation.first }

    assert_raises(RuntimeError, match: "A tenant admin changes who may edit the Org Graph in Org Graph settings") { change_back(grant) }
  end

  should "say a rename was already changed back before naming the unit's retirement since (#784)" do
    as_tenant { @structure.rename_unit(@platform, "Ledger", effective_on: "2026-01-10") }
    rename = latest(@platform)
    change_back(rename)
    as_tenant { @structure.retire_unit(@platform, effective_on: "2026-01-20") }

    assert_raises(RuntimeError, match: "This change has already been changed back") { change_back(as_tenant { rename.reload }) }
  end

  should "name the unit's retirement since before a restoration that can't come back while it stands (#784)" do
    as_tenant { @structure.rename_unit(@platform, "Ledger", effective_on: "2026-01-10") }
    rename = latest(@platform)
    change_back(rename)
    change_back(latest(@platform))
    as_tenant { @structure.retire_unit(@platform, effective_on: "2026-01-20") }

    assert_raises(RuntimeError, match: "Ledger is retired, so change its retirement back first") do
      change_back(as_tenant { rename.reload })
    end
  end

  should "check for a later change only once it holds the lock ordinary writes take" do
    as_tenant { @structure.rename_unit(@payments, "Payments Core", effective_on: "2026-02-01") }
    renamed = latest(@payments)
    repository = OrgGraph::Repository.new
    structure = @structure
    repository.define_singleton_method(:lock_structure) do |**options|
      structure.rename_unit(renamed.unit_id, "Payments Next", effective_on: "2026-02-01")
      super(**options)
    end

    assert_raises(RuntimeError, match: "Renaming Payments Next on 2026-02-01 replaced this") do
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM, repository:).change_back(renamed) }
    end
    assert_not renamed.reload.changed_back?
  end

  should "refuse a change another provider supplied" do
    hibob_unit = SecureRandom.uuid_v7
    as_tenant do
      @structure.set_level_provider(@divisions, "hibob", effective_on: "2026-01-01")
      @structure.create_unit(hibob_unit, "Design", level_id: @divisions, effective_on: "2026-01-01",
        provider: "hibob", external_ref: "d-1")
      @handler.set_membership(@ada.id, hibob_unit, provider: "hibob", effective_on: "2026-02-01")
    end

    assert_raises(RuntimeError, match: "#{HrisConfig.provider_label('hibob')} supplies this") { change_back(latest(hibob_unit)) }
    assert membership(@ada, hibob_unit)
  end

  should "change back as the actor, under the rights to make the inverse change" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
      @handler.set_membership(@ada.id, @platform, **ESPALIA)
    end

    assert_raises(OrgGraph::Authorization::Refused) { change_back(latest(@platform), actor: actor_for(@lead)) }

    as_tenant { @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 0.5) }
    change_back(latest(@payments), actor: actor_for(@lead))
    assert_equal @lead.id, latest(@payments).actor_id
  end

  should "say why it would refuse, without writing, and nothing where it would not" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
      @handler.set_membership(@ada.id, @platform, **ESPALIA)
    end
    lead = as_tenant { OrgGraph::ChangeBackHandler.new(actor: actor_for(@lead)) }
    count = as_tenant { OrgUnitActivity.count }

    assert_match "can change this membership", as_tenant { lead.refusal(latest(@platform)) }
    assert_nil as_tenant { lead.refusal(latest(@payments)) }
    assert_match "can't be changed back", as_tenant { lead.refusal(OrgUnitActivity.for_unit(@payments).last) }
    assert_equal count, as_tenant { OrgUnitActivity.count }
  end

  should "say a move needs rights at both ends before it is changed back" do
    as_tenant do
      @structure.add_unit_owner(@platform, @lead.id, effective_on: "2026-02-01")
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
    end
    lead = OrgGraph::ChangeBackHandler.new(actor: actor_for(@lead))

    assert_match "rights over both Platform and Payments", as_tenant { lead.refusal(latest(@platform)) }
    assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).refusal(latest(@platform)) }
  end

  context "#change_back_group" do
    setup do
      @grace = as_tenant { create(:person, tenant: @tenant) }
      as_tenant do
        @handler.record_person(@grace.id, **ESPALIA, employment_status: "employed")
        [ @ada, @grace ].each { |person| @handler.set_membership(person.id, @payments, **ESPALIA) }
      end
    end

    should "reverse every part, newest first, under one new cause" do
      as_tenant do
        request = OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
        request.move_membership(@ada.id, @platform, @engineering, effective_on: "2026-02-01")
        request.end_membership(@grace.id, @payments, **ESPALIA)
      end

      change_back_group("request-1")

      assert membership(@ada, @payments)
      assert_nil membership(@ada, @engineering)
      assert membership(@grace, @payments)
      parts = as_tenant { OrgUnitActivity.caused_by("request-1").to_a }
      assert parts.all?(&:changed_back?)
      inverses = as_tenant { OrgUnitActivity.where(changes_back_id: parts.map(&:event_id)).distinct.pluck(:correlation_id) }
      assert_equal 1, inverses.size
      assert_not_equal "request-1", inverses.first
    end

    should "write the inverses under the request's cause when there is one" do
      as_tenant { OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").end_membership(@ada.id, @payments, **ESPALIA) }

      AuditMetadata.with(acting_via: :web, correlation_id: "request-2") { change_back_group("request-1") }

      assert_equal "request-2", latest(@payments).cause_id
    end

    should "say why it would refuse the group, and nothing while every part can change back" do
      cause = latest(@payments).cause_id
      page = -> { OrgGraph::ChangeBackHandler.new(actor: SYSTEM) }

      assert_nil as_tenant { page.call.group_refusal(cause) }
      change_back(latest(@payments))
      assert_equal "This change has already been changed back", as_tenant { page.call.group_refusal(cause) }
    end

    should "refuse once one part has been changed back alone, and point to changing back the rest one at a time" do
      as_tenant do
        request = OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        [ @ada, @grace ].each { |person| request.end_membership(person.id, @payments, **ESPALIA) }
      end
      change_back(as_tenant { OrgUnitActivity.caused_by("request-1").first })

      assert_raises(RuntimeError, match: "one entry at a time") { change_back_group("request-1") }
    end

    should "change back a part changed back alone and then redone, with the rest of the request" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename))
      assert_equal "Billing", unit_name(@payments)

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_equal [ "Payments", "Platform" ], [ unit_name(@payments), unit_name(@platform) ]
    end

    should "point a redone part changed back alone to its restoration" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename))

      assert_raises(RuntimeError, match: "This was restored after its change back; change that restoration back instead") do
        change_back(rename)
      end
    end

    should "still refuse a redone part once another change follows its redo" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename))
      as_tenant { @structure.rename_unit(@payments, "Ledger", effective_on: "2026-02-01") }

      assert_raises(RuntimeError, match: "Renaming Ledger on 2026-02-01 replaced this") { change_back_group("request-1") }
      assert_equal "Ledger", unit_name(@payments)
    end

    should "refuse a part changed back again after its redo, as one still changed back" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename))
      change_back(inverse_of(inverse_of(rename)))

      assert_raises(RuntimeError, match: "one entry at a time") { change_back_group("request-1") }
      assert_equal "Core", unit_name(@platform)
    end

    should "date a redone part's change back on its redo's day, so the redo doesn't outlast it" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename), effective_on: "2026-03-01")

      change_back_group("request-1")

      assert_equal Date.new(2026, 3, 1), as_tenant { OrgUnitActivity.where(changes_back_id: rename.event_id).order(:position).last.effective_on }
      assert_equal "2026-02-01", rename.effective_on.to_s
    end

    should "refuse a part redone from a day before its own, naming it" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename), effective_on: "2026-01-15")

      reason = "A change to Billing was changed back, then restored from a day before it; change that back first"
      assert_equal reason, group_refusal("request-1")
      assert_raises(RuntimeError, match: "restored from a day before it") { change_back_group("request-1") }
      assert_equal "Core", unit_name(@platform)
    end

    should "change a request back again once changing it back whole was itself changed back" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename))
      change_back_group("request-1")
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group(latest(@platform).cause_id) }
      assert_equal "Billing", unit_name(@payments)

      assert_nil group_refusal("request-1")
      change_back_group("request-1")
      assert_equal [ "Payments", "Platform" ], [ unit_name(@payments), unit_name(@platform) ]
    end

    should "refuse a part restored from a later day when another part of the request made the same change" do
      as_tenant do
        request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.rename_unit(@payments, "Billing", effective_on: "2026-02-01")
        request.rename_unit(@payments, "Ledger", effective_on: "2026-02-01")
      end
      rename = as_tenant { OrgUnitActivity.caused_by("request-1").reorder(:position).last }
      change_back(rename)
      change_back(inverse_of(rename), effective_on: "2026-03-01")

      reason = "A change to Ledger was changed back, then restored from a later day, and another part of this " \
               "change made the same change; change that back first"
      assert_equal reason, group_refusal("request-1")
      assert_raises(RuntimeError, match: "restored from a later day") { change_back_group("request-1") }
    end

    should "date a redone part's change back by the restoration in force, not one changed back since" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename), effective_on: "2026-01-15")
      change_back(inverse_of(inverse_of(rename)))
      change_back(inverse_of(inverse_of(inverse_of(rename))), effective_on: "2026-03-01")

      assert_nil group_refusal("request-1")
      change_back_group("request-1")
      assert_equal Date.new(2026, 3, 1), as_tenant { OrgUnitActivity.find_by!(event_id: rename.reload.changed_back_by_id).effective_on }
    end

    should "date a redone part's change back on its own day when its first change back took effect later" do
      rename = renames_in_request
      change_back(rename, effective_on: "2026-03-01")
      change_back(inverse_of(rename))

      change_back_group("request-1")

      assert_equal Date.new(2026, 2, 1), as_tenant { OrgUnitActivity.find_by!(event_id: rename.reload.changed_back_by_id).effective_on }
      assert_equal "Payments", unit_name(@payments)
    end

    should "change back a lone membership add, changed back and restored, with the rest of its request" do
      add = restored_in_request { it.set_membership(@lead.id, @payments, **ESPALIA, allocation: 1.0) }

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_nil membership(@lead, @payments)
      assert add.reload.changed_back?
      assert_dated_every_day { |snapshot| assert_not(snapshot.memberships.any? { it.person_id == @lead.id && it.unit_id == @payments }) }
    end

    should "change back a membership end, changed back and restored, with the rest of its request" do
      as_tenant { @handler.set_membership(@ada.id, @payments, provider: "espalia", effective_on: "2026-01-01", allocation: 1.0) }
      restored_in_request { it.end_membership(@ada.id, @payments, **ESPALIA) }

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_equal Date.new(2026, 1, 1), membership(@ada, @payments).member_since
      assert_dated_every_day { |snapshot| assert(snapshot.memberships.any? { it.person_id == @ada.id && it.unit_id == @payments }) }
    end

    should "change back an owner removal, changed back and restored, with the rest of its request" do
      as_tenant { @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-01-01") }
      as_tenant do
        request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.remove_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
        request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      removal = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(removal)
      change_back(inverse_of(removal))

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_includes as_tenant { OrgUnit.find(@payments).own_owners.ids }, @lead.id
      assert_dated_every_day { |snapshot| assert_includes snapshot.units.find { it.id == @payments }.owner_ids, @lead.id }
    end

    should "change back a membership end restored on a later day with the rest of its request" do
      as_tenant { @handler.set_membership(@ada.id, @payments, provider: "espalia", effective_on: "2026-01-01", allocation: 1.0) }
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").end_membership(@ada.id, @payments, **ESPALIA)
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      ending = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(ending)
      change_back(inverse_of(ending), effective_on: "2026-03-01")

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_equal Date.new(2026, 1, 1), membership(@ada, @payments).member_since
      assert ending.reload.changed_back?
      assert_dated_every_day(through: Date.new(2026, 3, 4)) { |snapshot| assert(snapshot.memberships.any? { it.person_id == @ada.id && it.unit_id == @payments }) }
    end

    should "change back an owner removal restored on a later day with the rest of its request" do
      as_tenant { @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-01-01") }
      as_tenant do
        request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.remove_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
        request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      removal = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(removal)
      change_back(inverse_of(removal), effective_on: "2026-03-01")

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_includes as_tenant { OrgUnit.find(@payments).own_owners.ids }, @lead.id
      assert removal.reload.changed_back?
      assert_dated_every_day(through: Date.new(2026, 3, 4)) { |snapshot| assert_includes snapshot.units.find { it.id == @payments }.owner_ids, @lead.id }
    end

    should "change back the change back that withdrew an owner removal restored on a later day, dated history as before" do
      as_tenant { @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-01-01") }
      as_tenant do
        request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.remove_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
        request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      removal = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(removal)
      change_back(inverse_of(removal), effective_on: "2026-03-01")
      owned = owned_on_each_day(through: Date.new(2026, 3, 4))
      inverse_cause = new_cause { change_back_group("request-1") }
      withdrawal = as_tenant { OrgUnitActivity.caused_by(inverse_cause).find_by!(unit_id: @payments) }

      assert_nil group_refusal(inverse_cause)
      assert_nil as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).refusal(withdrawal) }
      change_back_group(inverse_cause)

      assert_equal owned, owned_on_each_day(through: Date.new(2026, 3, 4))
      assert_not_includes as_tenant { OrgUnit.find(@payments).own_owners.ids }, @lead.id
      assert_history_rebuilds_as_live
    end

    should "change back the change back of an owner removal restored on its own day, its own change back withdrawn" do
      removal = owner_removal_in_request
      change_back(removal, effective_on: "2026-03-01")
      change_back(inverse_of(removal))
      owned = owned_on_each_day(through: Date.new(2026, 3, 4))
      inverse_cause = new_cause { change_back_group("request-1") }

      assert_nil group_refusal(inverse_cause)
      change_back_group(inverse_cause)

      assert_equal owned, owned_on_each_day(through: Date.new(2026, 3, 4))
      assert_history_rebuilds_as_live
    end

    should "restore an owner removal on a later day once a withdrawal below it was withdrawn, as dated history does" do
      removal = owner_removal_in_request
      change_back(removal)
      change_back(inverse_of(removal))
      change_back(as_tenant { OrgUnitActivity.where(changes_back_id: inverse_of(removal).event_id).sole })
      restored = as_tenant { OrgUnitActivity.find_by!(event_id: removal.reload.change_backs.last.event_id) }

      assert_raises(RuntimeError, match: "so change this back on 2026-02-01 or later, or name no day") do
        change_back(restored, effective_on: "2026-01-15")
      end
      change_back(restored, effective_on: "2026-03-01")

      owned = owned_on_each_day(through: Date.new(2026, 3, 4))
      assert_equal [ true ], owned.select { |date, _| date.between?(Date.new(2026, 2, 1), Date.new(2026, 3, 1)) }.values.uniq
      assert_equal [ false ], owned.select { |date, _| date >= Date.new(2026, 3, 2) }.values.uniq
      assert_not_includes as_tenant { OrgUnit.find(@payments).own_owners.ids }, @lead.id
      assert_history_rebuilds_as_live
    end

    should "restore a rename or a move on a later day once a withdrawal on it was withdrawn, as dated history does" do
      as_tenant do
        request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.move_unit(@payments, @engineering, effective_on: "2026-02-01")
        request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      [ @payments, @platform ].each do |unit|
        entry = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: unit) }
        change_back(entry)
        change_back(inverse_of(entry))
        latest = as_tenant { OrgUnitActivity.where(unit_id: unit).order(:position).last }

        assert_raises(RuntimeError, match: "had a change back withdrawn and brought back") { change_back(latest, effective_on: "2026-01-15") }
        change_back(latest, effective_on: "2026-03-05")
      end

      before, after = [ "2026-03-04", "2026-03-05" ].map { |day| as_tenant { OrgGraph::AsOf.new(context: actor_for(@lead), date: Date.parse(day)).call } }
      assert_equal [ "Core", @engineering ], [ before.units.find { it.id == @platform }.name, before.units.find { it.id == @payments }.parent_id ]
      assert_equal as_tenant { [ OrgUnit.find(@platform).name, OrgUnit.find(@payments).parent_id ] },
                   [ after.units.find { it.id == @platform }.name, after.units.find { it.id == @payments }.parent_id ]
      assert_history_rebuilds_as_live
    end

    should "keep a membership end chain holding a withdrawn withdrawal to its latest step's own day" do
      as_tenant { OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").end_membership(@ada.id, @payments, **ESPALIA) }
      ending = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(ending)
      change_back(inverse_of(ending))
      latest = as_tenant { OrgUnitActivity.where(unit_id: @payments).order(:position).last }

      assert_raises(RuntimeError, match: "had a change back withdrawn and brought back, so change this back on 2026-02-01, or name no day") do
        change_back(latest, effective_on: "2026-03-05")
      end
    end

    should "refuse to change back a change back that withdrew a move restored on a later day" do
      as_tenant do
        request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.move_unit(@payments, @engineering, effective_on: "2026-02-01")
        request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      move = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(move)
      change_back(inverse_of(move), effective_on: "2026-03-01")
      inverse_cause = new_cause { as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-02-01") } }
      withdrawal = as_tenant { OrgUnitActivity.caused_by(inverse_cause).find_by!(unit_id: @payments) }

      assert_equal OrgGraph::ChangeBackHandler::WITHDREW_RESTORED, group_refusal(inverse_cause)
      assert_equal OrgGraph::ChangeBackHandler::WITHDREW_RESTORED, as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).refusal(withdrawal) }
      assert_raises(RuntimeError, match: OrgGraph::ChangeBackHandler::WITHDREW_RESTORED) { change_back_group(inverse_cause) }
    end

    should "refuse to change back a withdrawn withdrawal of an owner removal between its own day and the last step history dates" do
      removal = owner_removal_in_request
      change_back(removal)
      change_back(inverse_of(removal), effective_on: "2026-03-01")
      change_back_group(new_cause { change_back_group("request-1") })
      brought_back = as_tenant { OrgUnitActivity.where(unit_id: @payments).order(:position).last }
      refusal = "A change to Payments had a change back withdrawn and brought back, so change this back on 2026-02-01, " \
                "on 2026-03-02 or later, or name no day"

      [ "2026-01-15", "2026-02-15", "2026-03-01" ].each do |day|
        assert_raises(RuntimeError, match: refusal) { change_back(brought_back, effective_on: day) }
      end
      [ "2026-02-15", "2026-03-01" ].each do |day|
        assert_raises(RuntimeError, match: "had a change back withdrawn and brought back, so change this back on 2026-02-01") do
          as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: day) }
        end
      end
      change_back(brought_back, effective_on: "2026-03-02")
      assert_history_rebuilds_as_live
    end

    should "read a withdrawn withdrawal built through commands as History holds it, and settle it on its latest step's day" do
      removal = owner_removal_in_request
      change_back(removal)
      change_back(inverse_of(removal), effective_on: "2026-03-01")
      change_back_group(new_cause { change_back_group("request-1") })
      unowned_from = as_tenant { OrgFactPeriod.current.where(subject_id: @payments, fact: "owner", value: nil).sole.effective_from }
      entry = as_tenant { OrgUnitActivity.find_by!(event_id: removal.event_id) }

      assert_equal Date.new(2026, 3, 2), unowned_from
      assert_equal [ unowned_from - 1 ] * 2, as_tenant { [ entry.in_force_from, entry.in_force_again_from ] }
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-02-01") }
      assert_history_rebuilds_as_live
    end

    should "send a withdrawn withdrawal's change back to its restoration when History counts that from after its latest day" do
      removal = owner_removal_in_request
      change_back(removal, effective_on: "2026-02-15")
      change_back(inverse_of(removal), effective_on: "2026-03-01")
      change_back(inverse_of(inverse_of(removal)))
      change_back(inverse_of(inverse_of(inverse_of(removal))))

      [ "2026-03-01", nil ].each do |day|
        assert_raises(RuntimeError, match: "change its restoration back first") do
          as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", **{ effective_on: day }.compact) }
        end
      end
    end

    should "refuse a named day before the last dated step on an owner chain four withdrawals deep" do
      removal = owner_removal_in_request
      change_back(removal)
      change_back(inverse_of(removal), effective_on: "2026-03-01")
      change_back_group(new_cause { change_back_group("request-1") })
      2.times { change_back(as_tenant { OrgUnitActivity.where(unit_id: @payments).order(:position).last }) }
      latest = as_tenant { OrgUnitActivity.where(unit_id: @payments).order(:position).last }

      assert_raises(RuntimeError, match: "had a change back withdrawn and brought back") { change_back(latest, effective_on: "2026-02-15") }
      assert_raises(RuntimeError, match: "had a change back withdrawn and brought back") do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-02-15") }
      end
      change_back(latest, effective_on: "2026-03-02")
      assert_history_rebuilds_as_live
    end

    should "refuse to change back a withdrawn withdrawal of a membership between its own day and its last change" do
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").set_membership(@lead.id, @payments, **ESPALIA, allocation: 1.0)
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      add = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(add)
      change_back(inverse_of(add), effective_on: "2026-03-01")
      change_back_group(new_cause { change_back_group("request-1") })
      brought_back = as_tenant { OrgUnitActivity.where(unit_id: @payments).order(:position).last }

      assert_raises(RuntimeError, match: "had a change back withdrawn and brought back") { change_back(brought_back, effective_on: "2026-02-15") }
      change_back(brought_back, effective_on: "2026-03-01")
      assert_history_rebuilds_as_live
    end

    should "on every named day, refuse or settle a chain that holds a withdrawal of a withdrawal as dated history does" do
      chains = {
        owner: lambda {
          removal = owner_removal_in_request
          change_back(removal)
          change_back(inverse_of(removal), effective_on: "2026-03-01")
        },
        membership: lambda {
          as_tenant do
            OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").set_membership(@lead.id, @payments, **ESPALIA, allocation: 1.0)
            OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
          end
          add = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
          change_back(add)
          change_back(inverse_of(add), effective_on: "2026-03-01")
        }
      }
      chains[:same_day] = lambda {
        removal = owner_removal_in_request
        change_back(removal)
        change_back(inverse_of(removal))
      }
      chains[:owner_deep] = lambda {
        chains[:owner].call
        change_back_group(new_cause { change_back_group("request-1") })
        2.times { change_back(as_tenant { OrgUnitActivity.where(unit_id: @payments).order(:position).last }) }
      }
      paths = {
        single: ->(day) { change_back(as_tenant { OrgUnitActivity.where(unit_id: @payments).order(:position).last }, effective_on: day) },
        group: ->(day) { as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: day) } }
      }

      accepted = Hash.new { |hash, key| hash[key] = [] }
      chains.each do |chain, build|
        as_tenant do
          ActiveRecord::Base.transaction(requires_new: true) do
            build.call
            change_back_group(new_cause { change_back_group("request-1") }) unless chain == :owner_deep
            paths.each do |path, write|
              (Date.new(2026, 1, 25)..Date.new(2026, 3, 6)).each do |day|
                ActiveRecord::Base.transaction(requires_new: true) do
                  refused = begin
                    write.call(day.iso8601)
                    false
                  rescue RuntimeError
                    true
                  end
                  unless refused
                    assert_chain_settled(chain, "#{chain} #{path} #{day}")
                    accepted[[ chain, path ]] << day
                  end
                  raise ActiveRecord::Rollback
                end
              end
            end
            raise ActiveRecord::Rollback
          end
        end
      end

      later = ->(first) { [ Date.new(2026, 2, 1), *(first..Date.new(2026, 3, 6)) ] }
      chains.each_key do |chain|
        first = { membership: Date.new(2026, 3, 1), same_day: Date.new(2026, 2, 1) }.fetch(chain, Date.new(2026, 3, 2))
        paths.each_key { |path| assert_equal later.(first).uniq, accepted[[ chain, path ]], "#{chain} #{path}" }
      end
    end

    should "change back the change back that withdrew a membership add restored on a later day, dated history as before" do
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").set_membership(@lead.id, @payments, **ESPALIA, allocation: 1.0)
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      add = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(add)
      change_back(inverse_of(add), effective_on: "2026-03-01")
      member = member_on_each_day(through: Date.new(2026, 3, 4))
      held = membership(@lead, @payments).slice(:member_since, :effective_on)
      inverse_cause = new_cause { change_back_group("request-1") }

      assert_nil group_refusal(inverse_cause)
      change_back_group(inverse_cause)

      assert_equal held, membership(@lead, @payments).slice(:member_since, :effective_on)
      assert_equal member, member_on_each_day(through: Date.new(2026, 3, 4))
      assert_history_rebuilds_as_live
      as_tenant { Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::Members, tenant: @tenant) }
      assert_equal held, membership(@lead, @payments).slice(:member_since, :effective_on)
    end

    should "fold a person freshly from their stream as event by event, through a withdrawn withdrawal and a change after it" do
      withdraw_membership_withdrawal
      as_tenant { OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@lead.id, @payments, **ESPALIA, effective_on: "2026-03-10", allocation: 0.5) }
      events = as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@lead.id)).of_type(OrgGraph::MembershipFold::EVENTS).to_a }
      stepped = OrgGraph::MembershipFold.new

      assert_operator events.count { OrgGraph::MembershipFold.withdraws?(it) }, :>=, 3
      events.each do |event|
        stepped.apply(event)
        fresh = as_tenant { OrgGraph::MembershipFold.through(event) }
        assert_equal [ fresh.memberships, fresh.ends, fresh.periods ], [ stepped.memberships, stepped.ends, stepped.periods ], event.event_type
      end
      assert_in_delta 0.5, membership(@lead, @payments).allocation
    end

    should "rebuild History and Members once a person in a withdrawn withdrawal is forgotten" do
      withdraw_membership_withdrawal
      forget(@lead)

      assert_nothing_raised do
        as_tenant do
          Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::History, tenant: @tenant)
          Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::Members, tenant: @tenant)
        end
      end
    end

    should "rebuild History once an owner in a withdrawn withdrawal is forgotten" do
      removal = owner_removal_in_request
      change_back(removal)
      change_back(inverse_of(removal), effective_on: "2026-03-01")
      change_back_group(new_cause { change_back_group("request-1") })
      forget(@lead)

      assert_nothing_raised { as_tenant { Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::History, tenant: @tenant) } }
    end

    should "change back a membership add restored on a later day with the rest of its request" do
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").set_membership(@lead.id, @payments, **ESPALIA, allocation: 1.0)
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      add = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(add)
      change_back(inverse_of(add), effective_on: "2026-03-01")

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_nil membership(@lead, @payments)
      assert add.reload.changed_back?
      assert_dated_every_day(through: Date.new(2026, 3, 4)) do |snapshot|
        assert_not(snapshot.memberships.any? { it.person_id == @lead.id && it.unit_id == @payments })
      end
    end

    should "change back an owner add restored on a later day with the rest of its request" do
      as_tenant do
        request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.add_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
        request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      add = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(add)
      change_back(inverse_of(add), effective_on: "2026-03-01")

      assert_nil group_refusal("request-1")
      change_back_group("request-1")

      assert_not_includes as_tenant { OrgUnit.find(@payments).own_owners.ids }, @lead.id
      assert add.reload.changed_back?
      assert_dated_every_day(through: Date.new(2026, 3, 4)) { |snapshot| assert_not_includes snapshot.units.find { it.id == @payments }.owner_ids, @lead.id }
    end

    should "name the day after a later-day restoration of an ending as the first a named change back can use" do
      as_tenant { @handler.set_membership(@ada.id, @payments, provider: "espalia", effective_on: "2026-01-01", allocation: 1.0) }
      as_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").end_membership(@ada.id, @payments, **ESPALIA)
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
      end
      ending = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
      change_back(ending)
      change_back(inverse_of(ending), effective_on: "2026-03-01")

      assert_raises(RuntimeError, match: "in force again from 2026-03-02, so change this back on that day or later") do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-03-01") }
      end
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-03-02") }

      reader = actor_for(@lead)
      assert(as_tenant { OrgGraph::AsOf.new(context: reader, date: Date.new(2026, 3, 2)).call }.memberships.any? { it.person_id == @ada.id && it.unit_id == @payments })
    end

    should "refuse a redone part that went out of force again between its own day and its restoration" do
      rename = renames_in_request
      change_back(rename, effective_on: "2026-03-01")
      change_back(inverse_of(rename), effective_on: "2026-04-01")

      assert_raises(RuntimeError, match: "A change to Billing was changed back and restored on other days, so one " \
                                         "change back can't undo it; change its restoration back first") do
        change_back_group("request-1")
      end
      assert_equal "Billing", unit_name(@payments)
    end

    should "refuse a redone part whose restoration ends at a later-dated change back" do
      rename = renames_in_request
      change_back(rename, effective_on: "2026-03-01")
      change_back(inverse_of(rename), effective_on: "2026-02-15")

      assert_raises(RuntimeError, match: "so one change back can't undo it") { change_back_group("request-1") }
    end

    should "change a redone part back on a named day after its last restoration, though it left force between" do
      rename = renames_in_request
      change_back(rename, effective_on: "2026-03-01")
      change_back(inverse_of(rename), effective_on: "2026-04-01")

      assert_raises(RuntimeError, match: "in force again from 2026-04-01, so change this back on that day or later") do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-03-15") }
      end
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-05-01") }
      assert_equal "Payments", unit_name(@payments)
    end

    should "refuse a named day for a redone part whose restoration ended at a later-dated change back" do
      rename = renames_in_request
      change_back(rename, effective_on: "2026-03-01")
      change_back(inverse_of(rename), effective_on: "2026-02-15")

      assert_raises(RuntimeError, match: "so one change back can't undo it") do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-02-10") }
      end
    end

    should "refuse a named day for a redone part whose second stretch in force has ended" do
      rename = renames_in_request
      change_back(rename, effective_on: "2026-03-01")
      restoration = inverse_of(rename)
      change_back(restoration, effective_on: "2026-04-01")
      second = inverse_of(restoration)
      change_back(second, effective_on: "2026-06-01")
      change_back(inverse_of(second), effective_on: "2026-05-01")

      assert_raises(RuntimeError, match: "so one change back can't undo it") do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-07-01") }
      end
    end

    should "refuse a named day before a redone part's restoration" do
      rename = renames_in_request
      change_back(rename)
      change_back(inverse_of(rename), effective_on: "2026-03-01")

      assert_raises(RuntimeError, match: "in force again from 2026-03-01, so change this back on that day or later") do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group("request-1", effective_on: "2026-02-15") }
      end
    end

    should "change back a change alone in its request once its change back was itself changed back" do
      rename = as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@payments, "Billing", effective_on: "2026-02-01")
        OrgUnitActivity.find_by!(cause_id: "request-1")
      end
      change_back(rename)
      change_back(inverse_of(rename))

      assert_nil group_refusal("request-1")
      change_back_group("request-1")
      assert_equal "Payments", unit_name(@payments)
    end

    should "refuse an approved split as a whole, naming the part that can't be changed back" do
      billing = SecureRandom.uuid_v7
      as_tenant do
        @structure.create_unit(billing, "Billing", level_id: @squads, effective_on: "2026-01-01")
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "approval-1").apply_succession(
          SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ billing, @platform ],
          placements: { @ada.id => billing, @grace.id => @platform }, effective_on: "2026-07-01"
        )
      end

      assert_raises(RuntimeError, match: "Payments was retired through a succession, so it can't come back") do
        change_back_group("approval-1")
      end
      assert membership(@ada, billing)
      assert_not(as_tenant { OrgUnitActivity.caused_by("approval-1").any?(&:changed_back?) })
    end

    should "say the whole group was changed back once every part has been, not that only part was (#784)" do
      as_tenant do
        request = OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
        request.move_membership(@grace.id, @payments, @platform, effective_on: "2026-02-01")
      end
      as_tenant { OrgUnitActivity.caused_by("request-1").where(unit_id: @platform).to_a }.each { change_back(it) }

      assert_equal "This change has already been changed back", group_refusal("request-1")
      assert_raises(RuntimeError, match: "This change has already been changed back") { change_back_group("request-1") }
    end

    should "still say only part was changed back while another part stands (#784)" do
      as_tenant do
        request = OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
        request.move_membership(@grace.id, @payments, @platform, effective_on: "2026-02-01")
      end
      change_back(as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @platform, person_id: @ada.id) })

      assert_equal "Part of this change has already been changed back; change the rest back one entry at a time", group_refusal("request-1")
    end

    should "refuse the whole group once a change from outside it has overtaken any part" do
      as_tenant do
        request = OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        request.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01")
        request.move_membership(@grace.id, @payments, @platform, effective_on: "2026-02-01")
        @handler.set_membership(@grace.id, @platform, **ESPALIA, allocation: 0.5)
      end

      assert_raises(RuntimeError, match: "A change to someone's membership of Platform on 2026-02-01 replaced this") { change_back_group("request-1") }
      assert membership(@ada, @platform)
    end

    should "refuse a group still being written, rather than reverse a part it holds no lock for" do
      request = OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
      as_tenant { request.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01") }
      repository = OrgGraph::Repository.new
      grace, payments, platform = @grace, @payments, @platform
      repository.define_singleton_method(:lock_person) do |person_id|
        super(person_id)
        request.move_membership(grace.id, payments, platform, effective_on: "2026-02-01") if person_id != grace.id
      end

      assert_raises(RuntimeError, match: "still being written") do
        as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM, repository:).change_back_group("request-1") }
      end
      assert membership(@ada, @platform)
    end

    should "lock the structure before any person, and the people in a fixed order" do
      as_tenant do
        OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
          .rename_unit(@payments, "Payments Core", effective_on: "2026-02-01")
        request = OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
        [ @grace, @ada ].each { |person| request.move_membership(person.id, @payments, @platform, effective_on: "2026-02-01") }
      end
      repository = OrgGraph::Repository.new
      locked = []
      repository.define_singleton_method(:lock_stream) do |stream, **options|
        locked << stream
        super(stream, **options)
      end

      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM, repository:).change_back_group("request-1") }

      people = [ @ada, @grace ].map(&:id).sort.map { |id| EventStreamNaming.person_stream(id, tenant: @tenant) }
      assert_equal [ EventStreamNaming.org_structure_stream(tenant: @tenant), *people ], locked.uniq.first(3)
    end
  end

  def change_back_group(cause_id, actor: SYSTEM)
    as_tenant { OrgGraph::ChangeBackHandler.new(actor:).change_back_group(cause_id) }
  end

  def group_refusal(cause_id) = as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).group_refusal(cause_id) }

  def inverse_of(entry) = as_tenant { OrgUnitActivity.find_by!(changes_back_id: entry.event_id) }

  def unit_name(unit_id) = as_tenant { OrgUnit.find(unit_id).name }

  # A request of one membership change and a rename, whose membership change was changed back alone and then restored.
  def restored_in_request
    as_tenant do
      yield OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1")
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
    end
    part = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
    change_back(part)
    change_back(inverse_of(part))
    part
  end

  # An owner removal on 2026-02-01, in a request with a rename.
  def owner_removal_in_request
    as_tenant { @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-01-01") }
    as_tenant do
      request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
      request.remove_unit_owner(@payments, @lead.id, effective_on: "2026-02-01")
      request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
    end
    as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
  end

  def new_cause
    causes = as_tenant { OrgUnitActivity.distinct.pluck(:cause_id) }
    yield
    as_tenant { OrgUnitActivity.where.not(cause_id: causes).pick(:cause_id) }
  end

  def withdraw_membership_withdrawal
    as_tenant do
      OrgGraph::CommandHandler.new(actor: SYSTEM, cause_id: "request-1").set_membership(@lead.id, @payments, **ESPALIA, allocation: 1.0)
      OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1").rename_unit(@platform, "Core", effective_on: "2026-02-01")
    end
    add = as_tenant { OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments) }
    change_back(add)
    change_back(inverse_of(add), effective_on: "2026-03-01")
    change_back_group(new_cause { change_back_group("request-1") })
  end

  def forget(person)
    as_tenant do
      @handler.leave(person.id, **ESPALIA, effective_on: "2026-03-20")
      admin = create(:tenant_user, tenant: @tenant, role: :admin)
      OrgGraph::Forgetting.new(@tenant, hris: nil)
                          .forget(person.id, requested_by: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil), before_due: true)
    end
    assert person.reload.forgotten?
  end

  # History rebuilt from the events writes the rows the live writes left, and the dated snapshot names the owners
  # the Structure projection holds once every change has taken effect.
  def assert_history_rebuilds_as_live
    columns = OrgFactPeriod.column_names - %w[id]
    rows = -> { as_tenant { OrgFactPeriod.order(*columns).pluck(*columns) } }
    live = rows.call
    as_tenant { Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::History, tenant: @tenant) }

    assert_equal live, rows.call
    settled = as_tenant { OrgGraph::AsOf.new(context: actor_for(@lead), date: Date.new(2026, 3, 4)).call }
    assert_equal as_tenant { OrgUnit.find(@payments).own_owners.ids.sort }, settled.units.find { it.id == @payments }.owner_ids
  end

  # The Structure projection and dated history agree once every change has taken effect, and History rebuilt
  # from the events writes the rows the live writes left.
  def assert_chain_settled(chain, label)
    settled = OrgGraph::AsOf.new(context: actor_for(@lead), date: Date.new(2026, 3, 31)).call
    if chain.start_with?("owner")
      assert_equal OrgUnit.find(@payments).own_owners.ids.include?(@lead.id), settled.units.find { it.id == @payments }.owner_ids.include?(@lead.id), label
    else
      assert_equal OrgMembership.exists?(person: @lead, unit_id: @payments), settled.memberships.any? { it.person_id == @lead.id && it.unit_id == @payments }, label
    end
    columns = OrgFactPeriod.column_names - %w[id]
    live = OrgFactPeriod.order(*columns).pluck(*columns)
    Projections::Replayer.rebuild(projection_class: OrgGraph::Projections::History, tenant: @tenant)
    assert_equal live, OrgFactPeriod.order(*columns).pluck(*columns), label
  end

  def member_on_each_day(through:)
    reader = actor_for(@lead)
    (Date.new(2026, 1, 30)..through).to_h do |date|
      snapshot = as_tenant { OrgGraph::AsOf.new(context: reader, date:).call }
      [ date, snapshot.memberships.any? { it.person_id == @lead.id && it.unit_id == @payments } ]
    end
  end

  def owned_on_each_day(through:)
    reader = actor_for(@lead)
    (Date.new(2026, 1, 30)..through).to_h do |date|
      snapshot = as_tenant { OrgGraph::AsOf.new(context: reader, date:).call }
      [ date, snapshot.units.find { it.id == @payments }.owner_ids.include?(@lead.id) ]
    end
  end

  # Dated history on the request's day and the days after, each yielded to the block.
  def assert_dated_every_day(through: Date.new(2026, 2, 4))
    reader = actor_for(@lead)
    (Date.new(2026, 2, 1)..through).each do |date|
      yield as_tenant { OrgGraph::AsOf.new(context: reader, date:).call }
    end
  end

  # Renames Payments to Billing and Platform to Core in one request, and returns the first.
  def renames_in_request
    as_tenant do
      request = OrgGraph::StructureCommandHandler.new(actor: SYSTEM, cause_id: "request-1")
      request.rename_unit(@payments, "Billing", effective_on: "2026-02-01")
      request.rename_unit(@platform, "Core", effective_on: "2026-02-01")
      OrgUnitActivity.caused_by("request-1").find_by!(unit_id: @payments)
    end
  end
end
