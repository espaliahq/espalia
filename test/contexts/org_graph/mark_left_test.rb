# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

# Marking someone Espalia holds as left, and as back ([#700](https://github.com/espaliahq/espalia/issues/700)): one PersonLeft
# or PersonReturned through the same command a sync uses, with the refusals
# that keep an organisation from locking itself out.
class OrgGraph::MarkLeftTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include RebuildLock

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    in_tenant do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @editor = create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true,
                                     person: create(:person, tenant: @tenant))
      @member = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
    end
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "write a PersonLeft from Espalia that names who marked it, and take the person out of admission" do
    mark_left(:brook, on: Date.current - 3)

    event = last_status_event(:brook)
    assert_instance_of OrgGraph::Events::PersonLeft, event
    assert_equal({ provider: "espalia", effective_on: (Date.current - 3).iso8601, marked_by_id: @admin.person.id },
                 event.data.slice(:provider, :effective_on, :marked_by_id))
    assert_equal "inactive", @org[:brook].reload.status
    ended = in_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[:brook].id)).of_type(OrgGraph::Events::MembershipEnded).count }
    assert_equal 2, ended
  end

  should "let an Org Graph editor mark someone as left" do
    mark_left(:brook, as: @editor)

    assert_equal @editor.person.id, last_status_event(:brook).data[:marked_by_id]
  end

  should "let an editor and an admin each mark an ordinary member as left, and back" do
    [ @editor, @admin ].each do |actor|
      member = in_tenant { create(:person, tenant: @tenant) }
      mark_left_as(actor, member.id, effective_on: Date.current - 2)
      assert_equal "inactive", member.reload.status

      mark_returned_as(actor, member.id, effective_on: Date.current)
      assert_equal "active", member.reload.status
      assert_equal [ actor.person.id ] * 2, status_events_of(member).map { it.data[:marked_by_id] }
    end
  end

  should "write nothing when they already left on that date, and move the date when it differs" do
    mark_left(:brook, on: Date.current - 3)
    assert_no_difference -> { status_events(:brook).count } do
      mark_left(:brook, on: Date.current - 3)
    end

    mark_left(:brook, on: Date.current - 5)

    assert_equal (Date.current - 5).iso8601, last_status_event(:brook).data[:effective_on]
  end

  should "keep the membership end of a leaving marked by an admin with no person from being changed back" do
    account = in_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "ops@example.com")) }
    mark_left(:brook, as: account)

    in_tenant do
      cause = OrgUnitActivity.find_by!(event_id: last_status_event(:brook).event_id, unit_id: nil)
      assert_equal [ "status:#{@org[:brook].id}", nil, OrgGraph::ActivityFeed::ADMIN_OR_EDITOR ], [ cause.subject, cause.actor_id, OrgGraph::ActivityFeed.by(cause) ]
      ended = OrgUnitActivity.where(event_type: "MembershipEnded", person_id: @org[:brook].id)
      assert_equal 2, ended.count
      change_back = OrgGraph::ChangeBackHandler.new(actor: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person))
      ended.each { assert_equal OrgGraph::ChangeBackHandler::STATUS, change_back.refusal(it) }
    end
    assert_equal [ account.user.id ], status_events(:brook).map { it.data[:marked_by_user_id] }
  end

  should "name the membership a marker with no person acted through on their leaving and return (#1253)" do
    account = in_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: nil) }
    mark_left(:brook, on: Date.current - 2, as: account)
    mark_returned_as(account, @org[:brook].id, effective_on: Date.current)

    assert_equal [ { marked_by_user_id: account.user.id, acting_account_id: account.id } ] * 2,
                 status_events(:brook).map { it.data.slice(:marked_by_user_id, :acting_account_id, :as_platform_admin) }
    assert_equal [ OrgGraph::ActivityFeed::ADMIN_OR_EDITOR ] * 2, status_bys(:brook)
  end

  should "name a platform admin with no membership here on the leaving and return they mark (#1253)" do
    platform = AuthorizationContext.new(user: create(:user, global_admin: true), tenant_user: nil, person: nil)
    in_tenant do
      OrgGraph::CommandHandler.new(actor: platform).mark_left(@org[:brook].id, effective_on: Date.current - 2)
      OrgGraph::CommandHandler.new(actor: platform).mark_returned(@org[:brook].id, effective_on: Date.current)
    end

    assert_equal [ { marked_by_user_id: platform.user.id, as_platform_admin: true } ] * 2,
                 status_events(:brook).map { it.data.slice(:marked_by_user_id, :acting_account_id, :as_platform_admin) }
    assert_equal [ HrisLeavingsConfirmation::PLATFORM_ADMIN ] * 2, status_bys(:brook)
  end

  context "refusals" do
    should "refuse a unit owner or manager who is neither admin nor editor, with the same words for any id" do
      owner = in_tenant { create(:tenant_user, tenant: @tenant, role: :member, person: owner_of(:platform)) }
      manager = in_tenant { create(:tenant_user, tenant: @tenant, role: :member, person: manager_of(:brook)) }

      messages = [ owner, manager ].flat_map do |actor|
        [ @org[:brook].id, SecureRandom.uuid_v7 ].map do |id|
          assert_raises(OrgGraph::Authorization::Refused) { mark_left_as(actor, id, effective_on: Date.current) }.message
        end
      end

      assert_equal 1, messages.uniq.size
      assert_equal "employed", employment(:brook)
    end

    should "refuse in a tenant whose people the Org Graph doesn't hold yet" do
      @tenant.update_columns(org_graph_people_projected_at: nil)

      error = assert_raises(RuntimeError) { mark_left(:brook) }

      assert_equal "This organisation's people aren't held in the Org Graph yet", error.message
      assert_equal "active", @org[:brook].reload.status
    end

    should "refuse someone whose employment status an HRIS supplies" do
      hold_status_in_hibob(:brook)

      error = assert_raises(RuntimeError) { mark_left(:brook) }

      assert_equal "HiBob supplies employment_status; change it there", error.message
    end

    should "refuse the actor themselves, and a login with no person that carries their address" do
      in_tenant { @admin.person.update!(email: "admin@example.com") }
      error = assert_raises(RuntimeError) { mark_left_as(@admin, @admin.person.id, effective_on: Date.current) }
      assert_equal "You can't mark yourself as left", error.message

      stray = in_tenant do
        create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "brook@example.com"))
      end
      in_tenant { @org[:brook].update!(email: "brook@example.com") }

      assert_raises(RuntimeError, match: /yourself/) { mark_left_as(stray, @org[:brook].id, effective_on: Date.current) }
    end

    should "refuse a date after today, one before they started, and one early enough to be forgotten at once" do
      assert_raises(RuntimeError, match: /after today, #{Tenant.find(@tenant.id).today.iso8601}/) { mark_left(:brook, on: Date.current + 2) }

      in_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .sync_person(@org[:ada].id, provider: "espalia", effective_on: "2026-02-01",
                                                            employment_status: "employed", started_on: "2026-02-01")
      end
      assert_raises(RuntimeError, match: "They started on 2026-02-01, the earliest leaving date") do
        mark_left(:ada, on: Date.new(2026, 1, 20))
      end

      earliest = (Date.current - 7.years + 1).iso8601
      assert_raises(RuntimeError, match: "the earliest leaving date is #{earliest}") do
        mark_left(:brook, on: Date.current - 7.years)
      end
      assert_equal "employed", employment(:brook)
    end

    should "draw the line the scheduled run forgets at on the tenant's day, while the server's day is ahead of it" do
      travel_to Time.utc(2026, 12, 5, 5) do
        @tenant.update!(time_zone: "Pacific/Honolulu")
        assert_equal Date.new(2026, 12, 4), Tenant.find(@tenant.id).today

        assert_raises(RuntimeError, match: "the earliest leaving date is 2019-12-05") do
          mark_left(:brook, on: Date.new(2019, 12, 4))
        end
        mark_left(:brook, on: Date.new(2019, 12, 5))
      end

      assert_equal "left", employment(:brook)
    end

    should "name the day a leaving can first be recorded when the earliest leaving date is after today (#1112)" do
      start_ada_on(Date.current - 30)
      ahead = Date.current + 8
      travel_to(ahead + 2) do
        sync_ada(ahead, employment_status: "left", left_on: ahead.iso8601)
        sync_ada(ahead + 1, employment_status: "employed")
      end

      [ Date.current, ahead ].each do |on|
        assert_raises(RuntimeError, match: "No leaving can be recorded until #{ahead.iso8601}, the earliest leaving date") do
          mark_left(:ada, on:)
        end
      end
      travel_to(ahead) { mark_left(:ada, on: ahead) }
      assert_equal "left", employment(:ada)
    end

    should "write nothing for a marking that repeats the leaving held, though a floor is after today (#1112)" do
      start_ada_on(Date.current - 30)
      ahead = Date.current + 8
      travel_to(ahead + 2) do
        sync_ada(ahead, employment_status: "left", left_on: ahead.iso8601)
        sync_ada(ahead + 1, employment_status: "employed")
      end
      sync_ada(Date.current, employment_status: "left", left_on: Date.current.iso8601)

      assert_no_difference -> { status_events(:ada).count } do
        mark_left(:ada, on: Date.current)
      end
      assert_equal "left", employment(:ada)
    end

    should "name the latest floor when a start and a return both apply, and accept the date it names" do
      start_ada_on(Date.new(2026, 2, 1))
      mark_left(:ada, on: Date.current - 10)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 4)

      assert_raises(RuntimeError, match: "They returned on #{(Date.current - 4).iso8601}, so the earliest leaving date is #{(Date.current - 5).iso8601}") do
        mark_left(:ada, on: Date.new(2026, 1, 20))
      end
      mark_left(:ada, on: Date.current - 5)
      assert_equal "left", employment(:ada)
    end

    should "name the forgetting line over an older start, and accept the date it names" do
      start_ada_on(Date.current - 8.years)
      earliest = Date.current - 7.years + 1

      assert_raises(RuntimeError, match: "the earliest leaving date is #{earliest.iso8601}") do
        mark_left(:ada, on: Date.current - 9.years)
      end
      mark_left(:ada, on: earliest)
      assert_equal "left", employment(:ada)
    end
  end

  should "let a hire who hasn't started yet be marked as left today, before their start" do
    hire = in_tenant { create(:person, tenant: @tenant) }
    in_tenant do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .record_person(hire.id, provider: "espalia", effective_on: Date.current.iso8601,
                                                      employment_status: "pending", started_on: (Date.current + 14).iso8601)
    end

    mark_left_as(@admin, hire.id, effective_on: Date.current)

    assert in_tenant { OrgGraph::Repository.new.load_person(hire.id) }.left?
  end

  should "move a hire's leaving before starting to another day before their start" do
    hire = in_tenant { create(:person, tenant: @tenant) }
    in_tenant do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .record_person(hire.id, provider: "espalia", effective_on: (Date.current - 5).iso8601,
                                                      employment_status: "pending", started_on: (Date.current + 14).iso8601)
    end
    mark_left_as(@admin, hire.id, effective_on: Date.current)

    mark_left_as(@admin, hire.id, effective_on: Date.current - 2)

    assert_equal Date.current - 2, in_tenant { OrgGraph::Repository.new.load_person(hire.id) }.left_on
  end

  should "refuse to move the leaving of someone first recorded as left to before their start" do
    leaver = in_tenant { create(:person, tenant: @tenant, status: "inactive") }
    in_tenant do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .record_person(leaver.id, provider: "espalia", effective_on: (Date.current - 5).iso8601,
                                                        employment_status: "left", started_on: (Date.current - 100).iso8601,
                                                        left_on: (Date.current - 10).iso8601)
    end

    assert_raises(RuntimeError, match: "They started on #{(Date.current - 100).iso8601}, the earliest leaving date") do
      mark_left_as(@admin, leaver.id, effective_on: Date.current - 200)
    end
  end

  # Only a platform admin can be the one to mark the last admin: a tenant
  # admin is an admin the leaving leaves, and an editor can't mark an admin.
  context "the last admin" do
    setup do
      in_tenant do
        @sole = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, email: "sole@example.com"))
        @admin.update!(role: :member)
        @admin.user.update!(global_admin: true, global_admin_source: "seed")
      end
    end

    should "refuse a leaving that leaves no admitted admin" do
      error = assert_raises(RuntimeError) { mark_left_as(@admin, @sole.person.id, effective_on: Date.current) }

      assert_match(/no admin/, error.message)
      assert_equal "active", @sole.person.reload.status
    end

    should "let an ordinary member be marked as left when the organisation already has no admitted admin" do
      @sole.person.update_columns(status: "inactive")

      mark_left(:brook)

      assert_equal "inactive", @org[:brook].reload.status
    end

    should "count a login with no person that carries their address as one their leaving ends" do
      in_tenant do
        create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "sole@example.com"))
      end

      assert_raises(RuntimeError, match: /no admin/) { mark_left_as(@admin, @sole.person.id, effective_on: Date.current) }
    end

    should "read the admins from the database each time, even inside a query cache" do
      cached = []
      record = ->(*, payload) { cached << payload[:sql] if payload[:cached] && payload[:sql].include?("tenant_users") }

      in_tenant do
        ActiveRecord::Base.cache do
          ActiveSupport::Notifications.subscribed(record, "sql.active_record") { 2.times { @sole.person.leaving_ends_every_admin? } }
        end
      end

      assert_empty cached
    end

    should "refuse the leaving when a role change lands beside it, and write nothing" do
      other = in_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
      demote = ->(_event) { other.update_columns(role: "member") }
      unsubscribe = Rails.configuration.event_store.subscribe(demote, to: [ OrgGraph::Events::PersonLeft ])

      error = begin
        assert_raises(RuntimeError) { mark_left_as(@admin, @sole.person.id, effective_on: Date.current) }
      ensure
        unsubscribe.call
      end

      assert_equal "This would leave the organisation with no admin. Make someone else an admin first", error.message
      assert_equal "active", @sole.person.reload.status
      assert_equal "admin", other.reload.role
      in_tenant do
        assert_empty Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@sole.person.id)).of_type(OrgGraph::Events::PersonLeft).to_a
        assert_not HrisSyncIssue.exists?(kind: "no_admin")
      end
    end

    should "let them leave while another admin stays admitted" do
      in_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }

      mark_left_as(@admin, @sole.person.id, effective_on: Date.current)

      assert_equal "inactive", @sole.person.reload.status
    end
  end

  context "someone with admin access" do
    setup do
      in_tenant do
        @other_admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, email: "other@example.com"))
      end
    end

    should "refuse an editor marking them as left or returned, and write nothing" do
      words = "Only a tenant admin can mark someone with admin access as left or returned"

      assert_no_difference -> { status_events_of(@other_admin.person).count } do
        assert_raises(OrgGraph::Authorization::Refused, match: words) do
          mark_left_as(@editor, @other_admin.person.id, effective_on: Date.current)
        end
      end

      mark_left_as(@admin, @other_admin.person.id, effective_on: Date.current - 1)
      assert_raises(OrgGraph::Authorization::Refused, match: words) do
        mark_returned_as(@editor, @other_admin.person.id, effective_on: Date.current)
      end
      assert_equal "inactive", @other_admin.person.reload.status
    end

    should "count an admin login with no person that carries their address, as the last-admin check does" do
      ella = in_tenant { create(:person, tenant: @tenant, email: "ella@example.com") }
      in_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "ella@example.com")) }

      assert_raises(OrgGraph::Authorization::Refused) { mark_left_as(@editor, ella.id, effective_on: Date.current) }
      assert_equal "active", ella.reload.status
    end

    should "let a tenant admin mark another admin as left, and back" do
      mark_left_as(@admin, @other_admin.person.id, effective_on: Date.current - 1)
      assert_equal "inactive", @other_admin.person.reload.status

      mark_returned_as(@admin, @other_admin.person.id, effective_on: Date.current)
      assert_equal "active", @other_admin.person.reload.status
    end

    should "refuse a marking while the people columns are rebuilt, and write nothing" do
      mark_left_as(@other_admin, @admin.person.id, effective_on: Date.current - 1)

      while_rebuilding(@tenant, OrgGraph::Projections::PeopleColumns) do
        assert_equal "inactive", @admin.person.reload.status
        assert_no_difference -> { status_events_of(@other_admin.person).count } do
          assert_raises(ProjectionVersion::Rebuilding) { mark_left_as(@admin, @other_admin.person.id, effective_on: Date.current) }
        end
      end
      assert_equal "active", @other_admin.person.reload.status
    end
  end

  should "refuse both markings while the people columns are rebuilt, and write nothing" do
    mark_left(:cyril, on: Date.current - 1)

    while_rebuilding(@tenant, OrgGraph::Projections::PeopleColumns) do
      assert_no_difference -> { status_events(:brook).count + status_events(:cyril).count } do
        error = assert_raises(ProjectionVersion::Rebuilding) { mark_left(:brook) }
        assert_equal "The Org Graph is being rebuilt; try again in a minute.", error.message
        assert_raises(ProjectionVersion::Rebuilding) { mark_returned_as(@admin, @org[:cyril].id, effective_on: Date.current) }
      end
    end
    assert_equal %w[employed left], [ employment(:brook), employment(:cyril) ]
  end

  context "someone the Org Graph never recorded" do
    setup do
      @unrecorded = in_tenant { create(:person, tenant: @tenant, job_title: "Designer") }
    end

    should "record them from their row as the cut-over would, then leave them, in one write" do
      mark_left_as(@admin, @unrecorded.id, effective_on: Date.current)

      events = in_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@unrecorded.id)).to_a }
      assert_equal [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonLeft ], events.map(&:class)
      assert_equal({ provider: "espalia", effective_on: Date.current.iso8601, employment_status: "employed", title: "Designer" },
                   events.first.data.slice(:provider, :effective_on, :employment_status, :title))
      assert_equal "inactive", @unrecorded.reload.status
    end

    should "record them on the tenant's day, while the server's is ahead of it" do
      travel_to Time.utc(2026, 12, 5, 5) do
        @tenant.update!(time_zone: "Pacific/Honolulu")
        mark_left_as(@admin, @unrecorded.id, effective_on: Date.new(2026, 12, 4))
      end

      recorded = in_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@unrecorded.id)).first }
      assert_equal "2026-12-04", recorded.data[:effective_on]
    end

    should "refuse someone who has already left, or whom an HRIS carries, and record nothing" do
      gone = in_tenant { create(:person, tenant: @tenant, status: "inactive") }
      assert_raises(RuntimeError, match: "Their leaving isn't held in the Org Graph, so it can't be changed here") do
        mark_left_as(@admin, gone.id, effective_on: Date.current)
      end

      in_tenant { @unrecorded.update_columns(external_id: "bob-unrecorded", hris_source: "hibob") }
      assert_raises(RuntimeError, match: "They aren't in the Org Graph yet; their next sync records them") do
        mark_left_as(@admin, @unrecorded.id, effective_on: Date.current)
      end

      [ gone, @unrecorded ].each do |person|
        assert_empty in_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).to_a }
      end
      assert_equal "active", @unrecorded.reload.status
    end

    should "record nothing when the leaving is refused" do
      assert_raises(RuntimeError) { mark_left_as(@admin, @unrecorded.id, effective_on: Date.current + 1) }

      assert_empty in_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@unrecorded.id)).to_a }
    end
  end

  context "marking them as returned" do
    setup { mark_left(:brook, on: Date.current - 10) }

    should "write a PersonReturned from Espalia that names who marked it" do
      mark_returned_as(@admin, @org[:brook].id, effective_on: Date.current)

      event = last_status_event(:brook)
      assert_instance_of OrgGraph::Events::PersonReturned, event
      assert_equal [ "espalia", @admin.person.id ], event.data.values_at(:provider, :marked_by_id)
      assert_equal "active", @org[:brook].reload.status
    end

    should "refuse someone who hasn't left, a date after today and one before they left" do
      assert_raises(RuntimeError, match: "They haven't left") { mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current) }
      assert_raises(RuntimeError, match: /after today/) { mark_returned_as(@admin, @org[:brook].id, effective_on: Date.current + 1) }
      assert_raises(RuntimeError, match: "the earliest return date") do
        mark_returned_as(@admin, @org[:brook].id, effective_on: Date.current - 11)
      end
    end

    should "refuse a platform admin marking themselves, and a login with no person that carries their address" do
      in_tenant { @org[:brook].update!(email: "brook@example.com") }
      platform, stray = in_tenant do
        [ create(:tenant_user, tenant: @tenant, role: :member, person: @org[:brook], user: create(:user, global_admin: true)),
          create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "brook@example.com")) ]
      end

      assert_raises(RuntimeError, match: "You can't mark yourself as returned") do
        mark_returned_as(platform, @org[:brook].id, effective_on: Date.current)
      end
      error = assert_raises(OrgGraph::Authorization::Refused) { mark_returned_as(stray, @org[:brook].id, effective_on: Date.current) }
      assert_equal "Only a tenant admin or an Org Graph editor can change people's facts", error.message
      assert_equal "inactive", @org[:brook].reload.status
    end

    should "refuse a later leaving taking effect before their latest return, naming it" do
      mark_returned_as(@admin, @org[:brook].id, effective_on: Date.current - 4)
      refusal = "They returned on #{(Date.current - 4).iso8601}, so the earliest leaving date is #{(Date.current - 5).iso8601}"

      assert_raises(RuntimeError, match: refusal) { mark_left(:brook, on: Date.current - 6) }
      mark_left(:brook, on: Date.current - 2)
      assert_raises(RuntimeError, match: refusal) { mark_left(:brook, on: Date.current - 6) }
      mark_left(:brook, on: Date.current - 5)
      assert_equal (Date.current - 5).iso8601, last_status_event(:brook).data[:effective_on]
    end

    should "let a marking replace their latest return with a leaving the day before it" do
      mark_returned_as(@admin, @org[:brook].id, effective_on: Date.current - 4)
      mark_left(:brook, on: Date.current - 5)
      person = in_tenant { OrgGraph::Repository.new.load_person(@org[:brook].id) }

      assert_nil person.returned_on
      assert_equal Date.current - 5, person.left_on
    end

    should "let a leaving move back past the leaving before a return a marking withdrew, its membership end moving with it, each marking in activity" do
      start_ada_on(Date.current - 60)
      mark_left(:ada, on: Date.current - 10)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 4)
      mark_left(:ada, on: Date.current - 5)
      assert_equal (Date.current - 10).iso8601, membership_end(:ada), "the leaving that withdraws the return leaves the end where it was"

      mark_left(:ada, on: Date.current - 8)

      person = in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }
      assert_nil person.returned_on
      assert_equal Date.current - 8, person.left_on
      assert_equal (Date.current - 8).iso8601, membership_end(:ada)
      mark_left(:ada, on: Date.current - 11)
      assert_equal Date.current - 11, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.left_on
      assert_equal (Date.current - 11).iso8601, membership_end(:ada)
      markings = status_events(:ada)
      assert_equal 5, markings.size
      in_tenant do
        markings.each do |event|
          assert_equal @admin.person.id, OrgUnitActivity.find_by!(event_id: event.event_id, unit_id: nil).actor_id
        end
      end
    end

    should "hold no floor at a withdrawn return's leaving that ended no membership, only the standing return's" do
      start_ada_on(Date.current - 60)
      mark_left(:ada, on: Date.current - 30)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 20)
      mark_left(:ada, on: Date.current - 15)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 4)
      mark_left(:ada, on: Date.current - 5)

      refusal = "They returned on #{(Date.current - 20).iso8601}, so the earliest leaving date is #{(Date.current - 21).iso8601}"
      assert_raises(RuntimeError, match: refusal) { mark_left(:ada, on: Date.current - 25) }
      mark_left(:ada, on: Date.current - 15)

      person = in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }
      assert_equal [ Date.current - 20, Date.current - 15 ], [ person.returned_on, person.left_on ]
    end

    should "fall back to the leaving a corrected return followed, not the return it replaced, once a marking withdraws it" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      in_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .return_to_work(@org[:ada].id, provider: "espalia", effective_on: (Date.current - 40).iso8601)
      end
      mark_left(:ada, on: Date.current - 41)
      mark_left(:ada, on: Date.current - 80)

      person = in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }
      assert_equal [ nil, Date.current - 90, Date.current - 80 ], [ person.returned_on, person.withdrawn_from, person.left_on ]
    end

    should "bring back the return a marking withdrew once a later marking moves the leaving to on or after it" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 60)

      person = in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }
      assert_equal [ Date.current - 60, Date.current - 90, nil, Date.current - 60 ],
                   [ person.returned_on, person.return_followed, person.withdrawn_from, person.left_on ]
      assert_equal [ [ Date.current - 90, Date.current - 60 ] ], person.times_away
    end

    should "bring back only the return the latest leaving withdrew, not one a return since has left withdrawn" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 40)
      mark_left(:ada, on: Date.current - 41)
      mark_left(:ada, on: Date.current - 30)

      person = in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }
      assert_equal [ Date.current - 40, Date.current - 61, Date.current - 30 ], [ person.returned_on, person.return_followed, person.left_on ]
      assert_equal [ [ Date.current - 61, Date.current - 40 ] ], person.times_away
    end

    should "keep a withdrawn return withdrawn while the leaving stays before it" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 70)

      person = in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }
      assert_equal [ nil, Date.current - 90, Date.current - 70 ], [ person.returned_on, person.withdrawn_from, person.left_on ]
    end

    should "move the ends of the leaving a withdrawn return followed with each correction, and keep the last when the return comes back" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      assert_equal (Date.current - 90).iso8601, membership_end(:ada)

      mark_left(:ada, on: Date.current - 80)
      assert_equal (Date.current - 80).iso8601, membership_end(:ada)
      mark_left(:ada, on: Date.current - 95)
      assert_equal (Date.current - 95).iso8601, membership_end(:ada), "with its ends back, the leaving binds no correction"

      mark_left(:ada, on: Date.current - 50)
      assert_equal (Date.current - 95).iso8601, membership_end(:ada)
      assert_equal Date.current - 60, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.returned_on
    end

    should "leave an end a retirement capped under the return where the cap put it when the return comes back" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 95).iso8601) }
      assert_equal (Date.current - 95).iso8601, membership_end(:ada)

      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 50)

      assert_equal Date.current - 60, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.returned_on
      assert_equal (Date.current - 95).iso8601, membership_end(:ada)
    end

    should "keep the floor at the leaving a withdrawn return followed while a membership it ended changed after the return" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      in_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .set_membership(@org[:ada].id, ada_unit, provider: "espalia", effective_on: (Date.current - 60).iso8601, allocation: 1)
      end
      mark_left(:ada, on: Date.current - 61)

      refusal = "They left on #{(Date.current - 90).iso8601} before the return this leaving replaced, the earliest leaving date"
      assert_raises(RuntimeError, match: refusal) { mark_left(:ada, on: Date.current - 95) }
      mark_left(:ada, on: Date.current - 90)
    end

    should "give a return that comes back the ends it cleared where they stood, not the leaving it followed" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 40)
      mark_left(:ada, on: Date.current - 41)
      mark_left(:ada, on: Date.current - 30)

      assert_equal Date.current - 40, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.returned_on
      assert_equal (Date.current - 90).iso8601, membership_end(:ada)
    end

    should "hold an end a retirement capped before the return at the cap when the return comes back" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 95).iso8601) }
      assert_equal (Date.current - 95).iso8601, membership_end(:ada)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 50)

      assert_equal Date.current - 60, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.returned_on
      assert_equal (Date.current - 95).iso8601, membership_end(:ada)
    end

    should "keep an end a correction moved before a later retirement where the correction put it when the return comes back" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 95)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 92).iso8601) }
      mark_left(:ada, on: Date.current - 50)

      assert_equal Date.current - 60, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.returned_on
      assert_equal (Date.current - 95).iso8601, membership_end(:ada)
    end

    should "take a correction toward a leaving that already stands before a withdrawn return's, after a retirement capped its end" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 95)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 97).iso8601) }
      mark_left(:ada, on: Date.current - 96)

      assert_equal Date.current - 96, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.left_on
    end

    should "keep a capped end's way back to the correction a restored return now follows" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 95).iso8601) }
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 93)
      mark_left(:ada, on: Date.current - 50)

      assert_equal [ (Date.current - 95).iso8601, (Date.current - 93).iso8601 ], last_end_data.values_at(:effective_on, :uncapped_on).map(&:to_s)
      assert last_end_data[:capped_by_id]
    end

    should "name the retirement that holds a restored end where it stands" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 91)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 92).iso8601) }
      mark_left(:ada, on: Date.current - 50)

      assert_equal [ (Date.current - 92).iso8601, (Date.current - 91).iso8601 ], last_end_data.values_at(:effective_on, :uncapped_on).map(&:to_s)
      assert last_end_data[:capped_by_id]
    end

    should "give a restored end a retirement capped back the leaving its return follows, so a change back ends it there" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 80)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 92).iso8601) }
      mark_left(:ada, on: Date.current - 50)

      assert_equal [ (Date.current - 92).iso8601, (Date.current - 90).iso8601 ], last_end_data.values_at(:effective_on, :uncapped_on).map(&:to_s)
      retirement_id = last_end_data[:capped_by_id]
      in_tenant { OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).lift_membership_caps(@org[:ada].id, ada_unit, capped_by_id: retirement_id) }
      assert_equal (Date.current - 90).iso8601, membership_end(:ada)
    end

    should "keep a capped end's way back to a correction once its return is withdrawn and brought back again" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 95).iso8601) }
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 93)
      mark_left(:ada, on: Date.current - 50)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 50)

      assert_equal [ (Date.current - 95).iso8601, (Date.current - 93).iso8601 ], last_end_data.values_at(:effective_on, :uncapped_on).map(&:to_s)
      assert last_end_data[:capped_by_id]
    end

    should "keep taking a correction before a withdrawn return's leaving once one has stood there" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 95)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 97).iso8601) }
      mark_left(:ada, on: Date.current - 85)
      mark_left(:ada, on: Date.current - 96)

      assert_equal Date.current - 96, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.left_on
    end

    should "take the same correction again after a restored return's capped end is withdrawn once more" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 95).iso8601) }
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 98)
      mark_left(:ada, on: Date.current - 50)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 98)

      assert_equal Date.current - 98, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.left_on
      assert_equal (Date.current - 98).iso8601, membership_end(:ada)
    end

    should "take the same correction again after a change back lifts a restored return's capped end" do
      start_ada_on(Date.current - 100)
      mark_left(:ada, on: Date.current - 90)
      in_tenant { OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(ada_unit, effective_on: (Date.current - 95).iso8601) }
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 60)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 93)
      mark_left(:ada, on: Date.current - 50)
      retirement_id = last_end_data[:capped_by_id]
      in_tenant { OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).lift_membership_caps(@org[:ada].id, ada_unit, capped_by_id: retirement_id) }
      assert_equal (Date.current - 93).iso8601, membership_end(:ada)
      mark_left(:ada, on: Date.current - 61)
      mark_left(:ada, on: Date.current - 98)

      assert_equal Date.current - 98, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.left_on
    end

    should "name the day before a return as the earliest date, after a return days after its leaving" do
      start_ada_on(Date.current - 60)
      mark_left(:ada, on: Date.current - 10)
      mark_returned_as(@admin, @org[:ada].id, effective_on: Date.current - 4)

      assert_raises(RuntimeError, match: "They returned on #{(Date.current - 4).iso8601}, so the earliest leaving date is #{(Date.current - 5).iso8601}") do
        mark_left(:ada, on: Date.current - 12)
      end
      mark_left(:ada, on: Date.current - 5)

      assert_equal Date.current - 5, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.left_on, "the date the refusal named is accepted"
    end

    should "keep a marking from going before the leaving a sync's same-day return followed, that day accepted and repeatable" do
      start_ada_on(Date.current - 60)
      sync_ada(Date.current - 10, employment_status: "left", left_on: (Date.current - 10).iso8601)
      sync_ada(Date.current - 10, employment_status: "employed")
      assert_equal Date.current - 10, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.returned_on

      refusal = "They left on #{(Date.current - 10).iso8601} before returning on #{(Date.current - 10).iso8601}, the earliest leaving date"
      assert_raises(RuntimeError, match: refusal) { mark_left(:ada, on: Date.current - 11) }
      assert_raises(RuntimeError, match: refusal) { mark_left(:ada, on: Date.current - 15) }
      mark_left(:ada, on: Date.current - 10)
      mark_left(:ada, on: Date.current - 10)

      assert_equal Date.current - 10, in_tenant { OrgGraph::Repository.new.load_person(@org[:ada].id) }.left_on
    end

    should "refuse to return a hire who left before starting" do
      hire = in_tenant { create(:person, tenant: @tenant) }
      in_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .record_person(hire.id, provider: "espalia", effective_on: Date.current.iso8601,
                                                        employment_status: "pending", started_on: (Date.current + 14).iso8601)
      end
      mark_left_as(@admin, hire.id, effective_on: Date.current)

      assert_raises(RuntimeError, match: "They left before starting; record them again as a hire") do
        mark_returned_as(@admin, hire.id, effective_on: Date.current)
      end
      assert in_tenant { OrgGraph::Repository.new.load_person(hire.id) }.left?
    end

    should "return someone whose leaving the Org Graph holds with no date" do
      leaver = in_tenant { create(:person, tenant: @tenant) }
      in_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .record_person(leaver.id, provider: "espalia", effective_on: Date.current.iso8601, employment_status: "left")
      end
      assert_nil in_tenant { OrgGraph::Repository.new.load_person(leaver.id) }.left_on

      mark_returned_as(@admin, leaver.id, effective_on: Date.current)

      assert_equal "active", leaver.reload.status
    end

    should "refuse someone whose status an HRIS supplies" do
      hold_status_in_hibob(:brook)

      assert_raises(RuntimeError, match: /HiBob supplies employment_status/) do
        mark_returned_as(@admin, @org[:brook].id, effective_on: Date.current)
      end
    end

    should "refuse someone who has been forgotten" do
      in_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                .forget_person(@org[:brook].id, effective_on: Date.current, reason: "request", requested_by_id: @admin.id)
      end

      assert_raises(RuntimeError, match: "This person has been forgotten") do
        mark_returned_as(@admin, @org[:brook].id, effective_on: Date.current)
      end
    end

    should "refuse a member who is neither admin nor editor" do
      assert_raises(OrgGraph::Authorization::Refused) { mark_returned_as(@member, @org[:brook].id, effective_on: Date.current) }
    end
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def handler(tenant_user)
    OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person))
  end

  def mark_left(person, on: Date.current, as: @admin) = mark_left_as(as, @org[person].id, effective_on: on)

  def mark_left_as(actor, id, effective_on:) = in_tenant { handler(actor).mark_left(id, effective_on:) }

  def mark_returned_as(actor, id, effective_on:) = in_tenant { handler(actor).mark_returned(id, effective_on:) }

  def status_events(person)
    in_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[person].id))
           .of_type([ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]).to_a
    end
  end

  def last_status_event(person) = status_events(person).last

  def status_bys(person)
    in_tenant do
      OrgUnitActivity.where(event_id: status_events(person).map(&:event_id), unit_id: nil).order(:position)
                     .map { OrgGraph::ActivityFeed.by(it) }
    end
  end

  def status_events_of(row)
    in_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(row.id))
           .of_type([ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]).to_a
    end
  end

  def ada_unit
    in_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[:ada].id))
           .of_type(OrgGraph::Events::MembershipSet).first.data[:unit_id]
    end
  end

  # The last day of the person's latest membership period, as the stream holds it.
  def last_end_data
    in_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[:ada].id))
           .of_type([ OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipEndMoved ]).to_a.last.data
    end
  end

  def membership_end(person)
    in_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@org[person].id))
           .of_type([ OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipEndMoved ]).to_a.last.data[:effective_on].to_s
    end
  end

  def start_ada_on(day)
    in_tenant do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .sync_person(@org[:ada].id, provider: "espalia", effective_on: day.iso8601,
                                                          employment_status: "employed", started_on: day.iso8601)
    end
  end

  def sync_ada(day, **facts)
    in_tenant do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                              .sync_person(@org[:ada].id, provider: "espalia", effective_on: day.iso8601, **facts)
    end
  end

  def employment(person) = in_tenant { OrgGraph::Repository.new.load_person(@org[person].id) }.left? ? "left" : "employed"

  def hold_status_in_hibob(person)
    in_tenant do
      @org[person].update_columns(external_id: "bob-#{person}", hris_source: "hibob")
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .set_fact_provider("employment_status", "hibob", effective_on: Date.current)
    end
  end

  def owner_of(unit)
    person = create(:person, tenant: @tenant)
    OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).add_unit_owner(@org[unit], person.id, effective_on: Date.current)
    person
  end

  def manager_of(person)
    manager = create(:person, tenant: @tenant)
    OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                            .change_manager(@org[person].id, manager.id, provider: "espalia", effective_on: Date.current)
    assert_equal manager.id, @org[person].reload.manager_id
    manager
  end
end
