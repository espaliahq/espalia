# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/projection_replay"

class OrgGraph::Projections::UnitActivityTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers

  ESPALIA = { provider: "espalia", effective_on: "2026-02-01" }.freeze
  START = Time.zone.parse("2026-02-01 09:00")

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @departments, @squads = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    @payments, @platform = SecureRandom.uuid_v7, SecureRandom.uuid_v7

    travel_to START
    as_tenant do
      @ada, @lead = create_list(:person, 2, tenant: @tenant)
      @structure.define_taxonomy([ { level_id: @departments, name: "Department" }, { level_id: @squads, name: "Squad" } ], effective_on: "2026-01-01")
      @structure.create_unit(@payments, "Payments", level_id: @squads, effective_on: "2026-01-01", created_by_id: @lead.id)
      @structure.create_unit(@platform, "Platform", level_id: @squads, effective_on: "2026-01-01")
      [ @ada, @lead ].each { |person| @handler.record_person(person.id, **ESPALIA, employment_status: "employed") }
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def grants = AccountGrants::CommandHandler.new

  def marking = OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @lead))

  def organisation = as_tenant { OrgUnitActivity.for_organisation.to_a }

  def feed(unit_id)
    as_tenant { OrgUnitActivity.for_unit(unit_id).to_a }
  end

  def correct(on, current) = as_tenant { marking.correct_return(@ada.id, effective_on: on, current:) }

  def returned_on(day) = as_tenant { marking.mark_returned(@ada.id, effective_on: day) }

  def organisation_headlines
    reader = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @lead)
    as_tenant { OrgGraph::ActivityFeed.new(unit: nil, actor: reader).items.map(&:headline) }
  end

  should "list a unit's changes newest first, saying who, what, and when it took effect and was learned" do
    travel_to START + 1.day
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 1.0, set_by_id: @lead.id)
      @structure.rename_unit(@payments, "Payments Core", effective_on: "2026-01-15", renamed_by_id: @lead.id)
    end

    renamed, set, created = feed(@payments)
    assert_equal %w[UnitRenamed MembershipSet UnitCreated], [ renamed, set, created ].map(&:event_type)
    assert_equal [ @lead.id, "espalia", Date.new(2026, 1, 15), START + 1.day ],
      [ renamed.actor_id, renamed.provider, renamed.effective_on, renamed.learned_at ]
    assert_equal [ { "name" => "Payments" }, { "name" => "Payments Core" } ], [ renamed.before, renamed.after ]
    assert_equal [ nil, { "allocation" => 1.0, "role" => nil } ], [ set.before, set.after ]
    assert_equal [ @ada.id, "membership:#{@ada.id}" ], [ set.person_id, set.subject ]
    assert_equal @lead.id, created.actor_id
  end

  should "record a change of type with the type before and after, and who changed it" do
    as_tenant { @structure.change_unit_kind(@payments, @departments, effective_on: "2026-01-20", kind_changed_by_id: @lead.id) }

    changed = feed(@payments).first
    assert_equal [ "UnitKindChanged", "level", @lead.id, Date.new(2026, 1, 20) ],
                 [ changed.event_type, changed.subject, changed.actor_id, changed.effective_on ]
    assert_equal [ { "level_id" => @squads }, { "level_id" => @departments } ], [ changed.before, changed.after ]
    assert changed.reversible?
  end

  should "carry a membership's earlier terms into its next change and its end" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 1.0)
      @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 0.5, role: "Lead")
      @handler.end_membership(@ada.id, @payments, **ESPALIA)
    end

    ended, changed, = feed(@payments)
    assert_equal [ { "allocation" => 1.0, "role" => nil }, { "allocation" => 0.5, "role" => "Lead" } ],
      [ changed.before, changed.after ]
    assert_equal [ { "allocation" => 0.5, "role" => "Lead" }, nil ], [ ended.before, ended.after ]
  end

  should "show a move in both units, each naming the other" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 1.0)
      @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-01", moved_by_id: @lead.id)
    end

    left, arrived = feed(@payments).first, feed(@platform).first
    assert_equal [ "MembershipMoved", @platform, { "allocation" => 1.0, "role" => nil }, nil ],
      [ left.event_type, left.other_unit_id, left.before, left.after ]
    assert_equal [ @payments, nil, { "allocation" => 1.0, "role" => nil } ],
      [ arrived.other_unit_id, arrived.before, arrived.after ]
    assert_equal [ @lead.id, @lead.id ], [ left.actor_id, arrived.actor_id ]
    assert_equal left.event_id, arrived.event_id
  end

  should "record owners with no provider, as their events carry none, and unit moves with the parent they left" do
    engineering = SecureRandom.uuid_v7
    as_tenant do
      @structure.create_unit(engineering, "Engineering", level_id: @departments, effective_on: "2026-01-01")
      @structure.add_unit_owner(@payments, @lead.id, effective_on: "2026-02-01", added_by_id: @ada.id)
      @structure.move_unit(@payments, engineering, effective_on: "2026-02-01")
    end

    moved, owned, = feed(@payments)
    assert_equal [ "parent", { "parent_id" => nil }, { "parent_id" => engineering } ], [ moved.subject, moved.before, moved.after ]
    assert_equal [ "owner:#{@lead.id}", @lead.id, nil, @ada.id ],
      [ owned.subject, owned.person_id, owned.provider, owned.actor_id ]
  end

  should "show a succession in every unit it names, and keep each entry's cause" do
    successor = SecureRandom.uuid_v7
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @structure.create_unit(successor, "Payments Next", level_id: @squads, effective_on: "2026-02-01")
      @structure.record_succession(SecureRandom.uuid_v7, predecessor_ids: [ @payments ], successor_ids: [ successor ],
        effective_on: "2026-02-02", retire_predecessors: true)
    end

    assert_equal %w[MembershipMoved UnitSucceeded UnitCreated], feed(successor).map(&:event_type)
    types = feed(@payments).map(&:event_type)
    assert_includes types, "UnitSucceeded"
    assert_includes types, "UnitRetired"

    retired = feed(@payments).find { |entry| entry.event_type == "UnitRetired" }
    moved = feed(@payments).find { |entry| entry.event_type == "MembershipMoved" }
    assert_equal [ retired.event_id, successor ], [ moved.causation_id, moved.other_unit_id ]
  end

  should "name the plan change an entry's event was applied from, and none for a direct edit" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @structure.rename_unit(@payments, "Payments Core", effective_on: "2026-02-01", plan_id: "plan-7", plan_change_id: "change-3")
    end

    renamed, set, = feed(@payments)
    assert_equal %w[plan-7 change-3], [ renamed.plan_id, renamed.plan_change_id ]
    assert_nil set.plan_id
  end

  should "know whether an entry is still its fact's latest change" do
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA)
      @handler.set_membership(@lead.id, @payments, **ESPALIA)
    end

    lead, ada, = feed(@payments)
    assert lead.latest?
    assert ada.latest?

    as_tenant { @handler.end_membership(@ada.id, @payments, **ESPALIA) }
    assert_not ada.latest?
  end

  should "show a handover in the unit's feed, naming its provider and field but not its value" do
    travel_to START + 1.day
    product = SecureRandom.uuid_v7
    as_tenant do
      @structure.create_unit(product, "Product", level_id: @departments, effective_on: "2026-01-01")
      @structure.hand_over_level(@departments, "hibob", field: "work.department", matches: { product => "work.department/7" },
                                                        effective_on: "2026-02-01", set_by_id: @lead.id)
      @structure.hand_back_level(@departments, effective_on: "2026-02-02", set_by_id: @ada.id)
    end

    back, over, = feed(product)
    assert_equal %w[UnitHandedOver UnitHandedOver], [ back, over ].map(&:event_type)
    assert_equal [ "provider", @lead.id, "hibob" ], [ over.subject, over.actor_id, over.provider ]
    assert_equal [ { "provider" => "espalia", "field" => nil }, { "provider" => "hibob", "field" => "work.department" } ],
      [ over.before, over.after ]
    assert_equal [ @ada.id, { "provider" => "espalia", "field" => nil } ], [ back.actor_id, back.after ]
    assert_no_match(/7/, [ over.before, over.after ].to_json)
  end

  should "read the field of a handover written before the event named it from the unit's reference" do
    as_tenant do
      Rails.configuration.event_store.publish(
        OrgGraph::Events::UnitHandedOver.new(data: { unit_id: @payments, provider: "hibob", previous_provider: "espalia",
                                                     external_ref: "work.team/7", previous_external_ref: nil,
                                                     effective_on: "2026-02-01", handed_over_by_id: nil },
                                             metadata: { tenant_id: @tenant.id }),
        stream_name: EventStreamNaming.org_structure_stream(tenant: @tenant)
      )
    end

    assert_equal({ "provider" => "hibob", "field" => "work.team" }, feed(@payments).first.after)
  end

  context "with Org Graph editor grants" do
    setup do
      as_tenant { @account = create(:tenant_user, tenant: @tenant, person: @ada) }
    end

    should "record an editor added and removed as the organisation's, naming who did it" do
      as_tenant do
        grants.add(:org_graph_editor, @account, added_by_id: @lead.id, effective_on: Date.new(2026, 2, 1))
        grants.remove(:org_graph_editor, tenant_user_id: @account.id, person_id: @ada.id, removed_by_id: @lead.id)
      end

      removed, added = organisation
      assert_equal %w[OrgGraphEditorRemoved OrgGraphEditorAdded], [ removed.event_type, added.event_type ]
      assert_equal [ nil, nil ], [ removed.unit_id, added.unit_id ]
      assert_equal [ @lead.id, @lead.id ], [ removed.actor_id, added.actor_id ]
      assert_equal [ "editor:#{@account.id}", @ada.id ], [ added.subject, added.person_id ]
      assert_equal [ { "editor" => true, "already_held" => false }, { "editor" => true } ], [ added.after, removed.before ]
      assert_equal Date.new(2026, 2, 1), added.effective_on
      assert_not added.reversible?
      assert added.grant?
      assert_equal [ "UnitCreated" ], feed(@payments).map(&:event_type), "a unit's feed leaves out the organisation's entries"
    end

    should "record a grant held before it was an event with no actor" do
      as_tenant { grants.add(:org_graph_editor, @account, already_held: true) }

      held = organisation.sole
      assert_nil held.actor_id
      assert held.after["already_held"]
    end

    should "leave a planner grant out of the Org Graph's activity" do
      as_tenant { grants.add(:team_planner, @account, added_by_id: @lead.id) }

      assert_empty organisation
    end

    should "keep each organisation-wide entry's id across reset! + replay" do
      as_tenant do
        grants.add(:org_graph_editor, @account, added_by_id: @lead.id)
        grants.remove(:org_graph_editor, tenant_user_id: @account.id, person_id: @ada.id)
      end
      before = snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)

      OrgGraph::Projections::UnitActivity.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::UnitActivity, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)
      assert_equal 2, before[:unit_activities].count { it["unit_id"].nil? }
    end

    should "replay the same entries from another event store, in that store's order" do
      as_tenant do
        grants.add(:org_graph_editor, @account, added_by_id: @lead.id)
        grants.remove(:org_graph_editor, tenant_user_id: @account.id, person_id: @ada.id)
      end
      entries = -> { snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)[:unit_activities].map { it.except("position") } }
      before = entries.call
      events = Rails.configuration.event_store.read.of_type(OrgGraph::Projections::UnitActivity.handled_events).to_a
      elsewhere = RubyEventStore::Client.new(repository: RubyEventStore::InMemoryRepository.new)
      elsewhere.append(events)
      ids = events.map { ActiveRecord::Base.connection.quote(it.event_id) }.join(", ")
      %w[event_store_events_in_streams event_store_events].each { ActiveRecord::Base.connection.delete("DELETE FROM #{it} WHERE event_id IN (#{ids})") }

      OrgGraph::Projections::UnitActivity.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::UnitActivity, tenant: @tenant, event_store: elsewhere)

      assert_equal before, entries.call
    end
  end

  context "with someone marked as left in Espalia" do
    setup do
      @tenant.update_columns(org_graph_people_projected_at: Time.current)
      as_tenant { @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: @lead) }
    end

    should "record the leaving and the return as the organisation's, naming who marked them" do
      as_tenant do
        marking.mark_left(@ada.id, effective_on: Date.new(2026, 2, 1))
        marking.mark_returned(@ada.id, effective_on: Date.new(2026, 2, 1))
      end

      returned, left = organisation
      assert_equal %w[PersonReturned PersonLeft], [ returned.event_type, left.event_type ]
      assert_equal [ @lead.id, @lead.id ], [ returned.actor_id, left.actor_id ]
      assert_equal [ "status:#{@ada.id}", @ada.id, "espalia" ], [ left.subject, left.person_id, left.provider ]
      assert left.status?
      assert_not left.reversible?
    end

    should "credit a leaving stored with only a login to an admin or editor, not to Espalia (#1253)" do
      as_tenant do
        Rails.configuration.event_store.publish(
          OrgGraph::Events::PersonLeft.new(data: { person_id: @ada.id, **ESPALIA, marked_by_user_id: @admin.user.id },
                                           metadata: { tenant_id: @tenant.id }),
          stream_name: EventStreamNaming.person_stream(@ada.id)
        )
      end

      left = organisation.sole
      assert_equal [ "PersonLeft", nil, nil, false ], [ left.event_type, left.actor_id, left.actor_account_id, left.actor_as_platform_admin ]
      assert_equal OrgGraph::ActivityFeed::ADMIN_OR_EDITOR, OrgGraph::ActivityFeed.by(left)
    end

    should "leave out a leaving a sync wrote" do
      as_tenant { @handler.leave(@ada.id, provider: "espalia", effective_on: "2026-02-01") }

      assert_empty organisation
    end

    should "keep the entries and their ids across reset! + replay" do
      as_tenant { marking.mark_left(@ada.id, effective_on: Date.new(2026, 2, 1)) }
      before = snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)

      OrgGraph::Projections::UnitActivity.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::UnitActivity, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)
      assert_equal 1, before[:unit_activities].count { it["unit_id"].nil? }
    end
  end

  context "with a return someone corrected" do
    setup do
      travel_to Time.zone.parse("2026-06-01 09:00")
      @tenant.update_columns(org_graph_people_projected_at: Time.current)
      as_tenant { @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: @lead) }
    end

    should "keep the date it replaced and say what moved, with the earlier return's own entry beside it" do
      as_tenant { marking.mark_left(@ada.id, effective_on: Date.new(2026, 2, 1)) }
      returned_on(Date.new(2026, 3, 2))
      first = organisation.first
      correct(Date.new(2026, 3, 9), Date.new(2026, 3, 2))

      corrected = organisation.first
      assert_equal [ { "effective_on" => "2026-03-02" }, { "replaces_return" => first.event_id } ], [ corrected.before, corrected.after ]
      assert corrected.corrected_return?
      assert_not first.corrected_return?
      assert_equal [ "Corrected #{@ada.name}'s return from 2 Mar 2026 to 9 Mar 2026", "Marked #{@ada.name} as returned on 2 Mar 2026" ],
                   organisation_headlines.first(2)
      assert_equal "corrected 1 return", OrgUnitActivity::Group.new([ corrected ]).summary
    end

    should "leave out the date of a return a provider supplied, which has no entry to show it" do
      as_tenant do
        @handler.leave(@ada.id, provider: "espalia", effective_on: "2026-02-01")
        @handler.return_to_work(@ada.id, provider: "espalia", effective_on: "2026-03-02")
      end
      correct(Date.new(2026, 3, 9), Date.new(2026, 3, 2))

      corrected, = organisation
      assert_nil corrected.before
      assert corrected.corrected_return?
      assert_equal [ "Corrected #{@ada.name}'s return to 9 Mar 2026" ], organisation_headlines
    end

    should "fall back to a plain return when the return it replaced can't be read" do
      as_tenant do
        Rails.configuration.event_store.publish(
          OrgGraph::Events::PersonReturned.new(data: { person_id: @ada.id, provider: "espalia", effective_on: "2026-03-09",
                                                       marked_by_id: @lead.id, replaces_return: SecureRandom.uuid },
                                               metadata: { tenant_id: @tenant.id }),
          stream_name: EventStreamNaming.person_stream(@ada.id)
        )
      end

      returned, = organisation
      assert_equal [ nil, nil, false ], [ returned.before, returned.after, returned.corrected_return? ]
      assert_equal "Marked #{@ada.name} as returned on 9 Mar 2026", organisation_headlines.first
    end

    context "once the person is forgotten" do
      setup do
        as_tenant { marking.mark_left(@ada.id, effective_on: Date.new(2026, 2, 1)) }
        returned_on(Date.new(2026, 3, 2))
        correct(Date.new(2026, 3, 9), Date.new(2026, 3, 2))
        as_tenant do
          @handler.leave(@ada.id, provider: "espalia", effective_on: "2026-04-30")
          @handler.forget_person(@ada.id, effective_on: "2026-05-01", reason: "retention")
        end
      end

      should "drop the date it replaced, still reading as a correction" do
        corrected = organisation.find(&:corrected_return?)

        assert_nil corrected.before
        assert_equal "Corrected #{@ada.name}'s return to 9 Mar 2026", organisation_headlines.first
      end

      should "write no replaced date for them on reset! + replay" do
        before = snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)

        OrgGraph::Projections::UnitActivity.reset!(tenant: @tenant)
        Projections::Replayer.replay(projection_class: OrgGraph::Projections::UnitActivity, tenant: @tenant)

        assert_equal before, snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)
        assert organisation.select(&:corrected_return?).one?
        assert organisation.all? { it.before.nil? }
      end
    end

    should "keep the replaced date across reset! + replay" do
      as_tenant { marking.mark_left(@ada.id, effective_on: Date.new(2026, 2, 1)) }
      returned_on(Date.new(2026, 3, 2))
      correct(Date.new(2026, 3, 9), Date.new(2026, 3, 2))
      before = snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)

      OrgGraph::Projections::UnitActivity.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::UnitActivity, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)
    end
  end

  context "a membership end that moves" do
    setup do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 1.0)
        @handler.leave(@ada.id, provider: "espalia", effective_on: "2026-04-30")
        Rails.configuration.event_store.publish(
          OrgGraph::Events::MembershipEndMoved.new(data: { person_id: @ada.id, unit_id: @payments, provider: "espalia",
                                                           effective_on: "2026-05-31", was_on: "2026-04-30" },
                                                   metadata: { tenant_id: @tenant.id }),
          stream_name: EventStreamNaming.person_stream(@ada.id)
        )
      end
    end

    should "record the move as the membership's latest change, which can't be changed back" do
      moved, ended = feed(@payments)

      assert_equal %w[MembershipEndMoved MembershipEnded], [ moved.event_type, ended.event_type ]
      assert_equal [ "membership:#{@ada.id}", @ada.id, Date.new(2026, 5, 31), nil, nil ],
                   [ moved.subject, moved.person_id, moved.effective_on, moved.before, moved.after ]
      assert_not moved.reversible?
      assert_not ended.latest?
    end

    should "say what moved, in a group and in the feed" do
      items = as_tenant do
        admin = create(:tenant_user, tenant: @tenant, role: :admin, person: @lead)
        reader = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: @lead)
        OrgGraph::ActivityFeed.new(unit: OrgUnit.find(@payments), actor: reader).items
      end

      assert_equal "moved the last day of 1 person", items.first.group.summary
      assert_equal "Moved #{@ada.name}'s last day to 31 May 2026", items.first.parts.first.description
    end

    should "keep the entries across reset! + replay" do
      before = snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)

      OrgGraph::Projections::UnitActivity.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::UnitActivity, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)
    end
  end

  context "rebuild contract" do
    should "reset! + replay produce identical read-model state, including the stable ids" do
      travel_to START + 3.days
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 1.0)
        @handler.set_membership(@ada.id, @payments, **ESPALIA, allocation: 0.5)
        @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-02-03")
        @structure.rename_unit(@platform, "Platform Core", effective_on: "2026-02-03")
        product = SecureRandom.uuid_v7
        @structure.create_unit(product, "Product", level_id: @departments, effective_on: "2026-01-01")
        @structure.hand_over_level(@departments, "hibob", field: "work.department",
                                                          matches: { product => "work.department/7" }, effective_on: "2026-02-03")
        @structure.hand_back_level(@departments, effective_on: "2026-02-04")
      end

      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .define_taxonomy([ { level_id: SecureRandom.uuid_v7, name: "Team" } ], effective_on: "2026-01-01")
      end
      ActsAsTenant.with_tenant(other) do
        level = OrgTaxonomyLevel.pick(:id)
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .create_unit(SecureRandom.uuid_v7, "Elsewhere", level_id: level, effective_on: "2026-01-01")
      end

      before = snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)
      assert_equal 10, before[:unit_activities].size

      OrgGraph::Projections::UnitActivity.reset!(tenant: @tenant)
      as_tenant { assert_equal 0, OrgUnitActivity.count }
      ActsAsTenant.with_tenant(other) { assert_equal 1, OrgUnitActivity.count }

      Projections::Replayer.replay(projection_class: OrgGraph::Projections::UnitActivity, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::UnitActivity, @tenant)
    end
  end
end
