# frozen_string_literal: true

require "test_helper"

# A later leaving date a sync sends before its day waits for that day, so a
# provider that then stops sending it can't leave the old date in place (#943).
class OrgGraph::UpcomingLeavingTest < ActiveSupport::TestCase
  ESPALIA = { provider: "espalia" }.freeze

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    as_tenant do
      @sam = create(:person, tenant: @tenant)
      @handler.record_person(@sam.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
      sync("2026-03-01", left_on: "2026-02-28")
    end
  end

  def account(digest) = Tenant::HrisConnection.new(digest:, legacy_digest: nil)

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def person = as_tenant { OrgGraph::Repository.new.load_person(@sam.id) }

  def sync(on, status = "left", **dates)
    as_tenant { @handler.sync_person(@sam.id, **ESPALIA, effective_on: on, employment_status: status, **dates) }
  end

  def apply(on) = as_tenant { @handler.apply_upcoming_leaving(@sam.id, today: Date.parse(on)) }

  def events_of(klass)
    as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@sam.id)).of_type(klass).to_a }
  end

  should "record a later date as upcoming and leave the leaving where it is" do
    sync("2026-03-05", left_on: "2026-03-31")

    assert_equal Date.new(2026, 2, 28), person.left_on
    assert_equal({ left_on: Date.new(2026, 3, 31), provider: "espalia", upcoming_since: Date.new(2026, 3, 5) }, person.upcoming_leaving)
  end

  should "record no later date from a sync that no longer runs under the settings it began with" do
    sync("2026-03-05", left_on: "2026-03-31", syncing_as: -> { false })

    assert_nil person.upcoming_leaving
    assert_empty events_of(OrgGraph::Events::UpcomingLeavingDateRecorded)
  end

  should "leave the upcoming date in place when such a sync sends another" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-06", left_on: "2026-04-30", syncing_as: -> { false })

    assert_equal Date.new(2026, 3, 31), person.upcoming_leaving[:left_on]
  end

  should "record no later date for someone first recorded by such a sync" do
    as_tenant do
      ana = create(:person, tenant: @tenant)
      @handler.sync_person(ana.id, **ESPALIA, effective_on: "2026-03-05", employment_status: "left", started_on: "2025-06-01",
                                              left_on: "2026-03-31", syncing_as: -> { false })

      assert_nil OrgGraph::Repository.new.load_person(ana.id).upcoming_leaving
    end
  end

  should "keep the account a sync ran under on the date it records" do
    sync("2026-03-05", left_on: "2026-03-31", syncing_as: -> { account("account-a") })

    assert_equal [ "account-a" ], events_of(OrgGraph::Events::UpcomingLeavingDateRecorded).map { it.data[:connection_digest] }
  end

  should "record the same date again when another account sends it" do
    sync("2026-03-05", left_on: "2026-03-31", syncing_as: -> { account("account-a") })
    sync("2026-03-06", left_on: "2026-03-31", syncing_as: -> { account("account-b") })

    assert_equal %w[account-a account-b], events_of(OrgGraph::Events::UpcomingLeavingDateRecorded).map { it.data[:connection_digest] }
  end

  should "stamp a date recorded before dates carried an account with the account that sends it again, once, keeping the day it arrived" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-10", left_on: "2026-03-31", syncing_as: -> { account("account-a") })

    assert_equal 0, sync("2026-03-12", left_on: "2026-03-31", syncing_as: -> { account("account-a") })
    recorded = events_of(OrgGraph::Events::UpcomingLeavingDateRecorded).map { it.data.values_at(:connection_digest, :effective_on, :upcoming_since) }
    assert_equal [ [ nil, "2026-03-05", nil ], [ "account-a", "2026-03-10", "2026-03-05" ] ], recorded
    assert_equal Date.new(2026, 3, 5), person.upcoming_leaving[:upcoming_since]
    assert_equal [ Date.new(2026, 3, 5) ], as_tenant { OrgUpcomingLeaving.pluck(:upcoming_since) }
    assert_equal :disconnected, as_tenant { @handler.apply_upcoming_leaving(@sam.id, today: Date.new(2026, 3, 31), connected_as: -> { Tenant::HrisSync.new(connection: account("account-b"), writes: true) }) }
  end

  should "stamp a date carrying the digest releases before this one stored with the account's digest now, once, keeping the day it arrived" do
    sync("2026-03-05", left_on: "2026-03-31", syncing_as: -> { account("old-a") })
    now = Tenant::HrisConnection.new(digest: "new-a", legacy_digest: "old-a")
    sync("2026-03-10", left_on: "2026-03-31", syncing_as: -> { now })

    assert_equal 0, sync("2026-03-12", left_on: "2026-03-31", syncing_as: -> { now })
    recorded = events_of(OrgGraph::Events::UpcomingLeavingDateRecorded).map { it.data.values_at(:connection_digest, :upcoming_since) }
    assert_equal [ [ "old-a", nil ], [ "new-a", "2026-03-05" ] ], recorded
    assert_equal Date.new(2026, 3, 5), person.upcoming_leaving[:upcoming_since]
  end

  should "carry the day a stamped date first arrived onto the leaving it writes" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-10", left_on: "2026-03-31", syncing_as: -> { account("account-a") })

    assert_equal :applied, as_tenant { @handler.apply_upcoming_leaving(@sam.id, today: Date.new(2026, 3, 31), connected_as: -> { Tenant::HrisSync.new(connection: account("account-a"), writes: true) }) }
    assert_equal "2026-03-05", events_of(OrgGraph::Events::PersonLeft).last.data[:upcoming_since]
  end

  should "drop a date another account sent as disconnected on its day, and write one the current account sent" do
    sync("2026-03-05", left_on: "2026-03-31", syncing_as: -> { account("account-a") })

    assert_equal :disconnected, as_tenant { @handler.apply_upcoming_leaving(@sam.id, today: Date.new(2026, 3, 31), connected_as: -> { Tenant::HrisSync.new(connection: account("account-b"), writes: true) }) }
    assert_nil person.upcoming_leaving
    assert_equal Date.new(2026, 2, 28), person.left_on

    sync("2026-04-01", left_on: "2026-04-30", syncing_as: -> { account("account-b") })
    assert_equal :applied, as_tenant { @handler.apply_upcoming_leaving(@sam.id, today: Date.new(2026, 4, 30), connected_as: -> { Tenant::HrisSync.new(connection: account("account-b"), writes: true) }) }
    assert_equal Date.new(2026, 4, 30), person.left_on
  end

  should "write a date dropped as disconnected on its day when the next sync still sends it" do
    sync("2026-03-05", left_on: "2026-03-31", syncing_as: -> { account("new-a") })

    assert_equal :disconnected, as_tenant { @handler.apply_upcoming_leaving(@sam.id, today: Date.new(2026, 3, 31), connected_as: -> { Tenant::HrisSync.new(connection: account("old-a"), writes: true) }) }
    sync("2026-04-01", left_on: "2026-03-31", syncing_as: -> { account("new-a") })

    assert_equal Date.new(2026, 3, 31), person.left_on
    assert_nil person.upcoming_leaving
  end

  should "write a date that carries no account, whatever account the tenant has now" do
    sync("2026-03-05", left_on: "2026-03-31")

    assert_equal :applied, as_tenant { @handler.apply_upcoming_leaving(@sam.id, today: Date.new(2026, 3, 31), connected_as: -> { Tenant::HrisSync.new(connection: account("account-b"), writes: true) }) }
  end

  should "write nothing when a sync sends the upcoming date again" do
    sync("2026-03-05", left_on: "2026-03-31")

    assert_equal 0, sync("2026-03-06", left_on: "2026-03-31")
    assert_equal Date.new(2026, 3, 5), person.upcoming_leaving[:upcoming_since]
  end

  should "record a different later date in place of the first" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-06", left_on: "2026-04-15")

    assert_equal({ left_on: Date.new(2026, 4, 15), provider: "espalia", upcoming_since: Date.new(2026, 3, 6) }, person.upcoming_leaving)
  end

  should "keep the upcoming date when a sync sends no date" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-10")

    assert_equal Date.new(2026, 3, 31), person.upcoming_leaving[:left_on]
  end

  should "drop the upcoming date as superseded when a sync goes back to the leaving date the stream records" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-06", left_on: "2026-02-28")

    assert_nil person.upcoming_leaving
    assert_equal Date.new(2026, 2, 28), person.left_on
    assert_equal [ "superseded" ], events_of(OrgGraph::Events::UpcomingLeavingDateDropped).map { it.data[:reason] }
  end

  should "clear the upcoming date when a sync corrects the leaving to a date that has come" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-06", left_on: "2026-03-02")

    assert_nil person.upcoming_leaving
    assert_equal Date.new(2026, 3, 2), person.left_on
    assert_empty events_of(OrgGraph::Events::UpcomingLeavingDateDropped)
  end

  should "keep the upcoming date when a pending report for the leaver sends no date" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-06", "pending", started_on: "2026-04-15")

    assert person.left?
    assert_equal Date.new(2026, 3, 31), person.upcoming_leaving[:left_on]
  end

  should "record a different later date from a pending report for the leaver in place of the first" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-06", "pending", started_on: "2026-04-15", left_on: "2026-04-10")

    assert person.left?
    assert_equal({ left_on: Date.new(2026, 4, 10), provider: "espalia", upcoming_since: Date.new(2026, 3, 6) }, person.upcoming_leaving)
  end

  should "keep the upcoming date and write it on its day when a pending report sends the new contract's end" do
    sync("2026-03-05", left_on: "2026-03-31")

    assert_equal 0, sync("2026-03-06", "pending", started_on: "2026-04-15", left_on: "2026-12-31")
    assert_equal Date.new(2026, 3, 31), person.upcoming_leaving[:left_on]
    assert_equal :applied, apply("2026-03-31")
    assert_equal Date.new(2026, 3, 31), person.left_on
  end

  should "change nothing when a pending report for the leaver sends a later date and no start" do
    sync("2026-03-05", left_on: "2026-03-31")

    assert_equal 0, sync("2026-03-06", "pending", left_on: "2026-04-10")
    assert_equal({ left_on: Date.new(2026, 3, 31), provider: "espalia", upcoming_since: Date.new(2026, 3, 5) }, person.upcoming_leaving)
  end

  should "drop the upcoming date when a pending report for the leaver sends a date it rules out" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-06", "pending", started_on: "2026-04-15", left_on: "2025-01-01")

    assert person.left?
    assert_nil person.upcoming_leaving
    assert_equal Date.new(2026, 2, 28), person.left_on
    assert_equal [ "superseded" ], events_of(OrgGraph::Events::UpcomingLeavingDateDropped).map { it.data[:reason] }
  end

  should "change nothing when a pending report for the leaver sends a date that has come" do
    kim, squad = as_tenant do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      level, unit = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      structure.define_taxonomy([ { level_id: level, name: "Squad" } ], effective_on: "2025-06-01")
      structure.create_unit(unit, "Payments", level_id: level, effective_on: "2025-06-01")
      kim = create(:person, tenant: @tenant)
      @handler.record_person(kim.id, **ESPALIA, effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
      @handler.set_membership(kim.id, unit, **ESPALIA, effective_on: "2025-06-01")
      @handler.sync_person(kim.id, **ESPALIA, effective_on: "2026-03-01", employment_status: "left", left_on: "2026-02-28")
      @handler.sync_person(kim.id, **ESPALIA, effective_on: "2026-03-05", employment_status: "left", left_on: "2026-03-31")
      [ kim, unit ]
    end
    stream = -> { as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(kim.id)).to_a } }
    membership_ends = stream.call.grep(OrgGraph::Events::MembershipEnded).map { it.data.values_at(:unit_id, :effective_on) }
    events_before = stream.call.size

    written = as_tenant do
      @handler.sync_person(kim.id, **ESPALIA, effective_on: "2026-03-06", employment_status: "pending",
                                              started_on: "2026-04-15", left_on: "2026-01-15")
    end
    kept = as_tenant { OrgGraph::Repository.new.load_person(kim.id) }

    assert_equal 0, written
    assert_equal events_before, stream.call.size
    assert_equal Date.new(2026, 2, 28), kept.left_on
    assert_equal Date.new(2026, 3, 31), kept.upcoming_leaving[:left_on]
    assert_equal Date.new(2026, 2, 28), as_tenant { OrgLeaver.find_by!(person_id: kim.id).left_on }
    assert_equal [ [ squad, "2026-02-28" ] ], membership_ends
  end

  should "clear the upcoming date when they come back" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-07", "employed")

    assert_nil person.upcoming_leaving
    assert_nil apply("2026-03-31")
  end

  should "take the date from a new provider that sends it again, so the job checks the one now supplying it" do
    sync("2026-03-05", left_on: "2026-03-31")
    aggregate = person
    aggregate.match_status("left", provider: "hibob", effective_on: "2026-03-06", left_on: "2026-03-31")

    assert_equal [ OrgGraph::Events::UpcomingLeavingDateRecorded ], aggregate.unpublished_events.map(&:class)
    assert_equal({ left_on: Date.new(2026, 3, 31), provider: "hibob", upcoming_since: Date.new(2026, 3, 6) }, aggregate.upcoming_leaving)
  end

  should "record nothing when the same provider sends the same date again" do
    sync("2026-03-05", left_on: "2026-03-31")
    aggregate = person
    aggregate.match_status("left", **ESPALIA, effective_on: "2026-03-06", left_on: "2026-03-31")

    assert_empty aggregate.unpublished_events.to_a
  end

  should "hold no upcoming date from a first sync when it falls before the start" do
    kim = as_tenant { create(:person, tenant: @tenant) }
    as_tenant do
      @handler.sync_person(kim.id, **ESPALIA, effective_on: "2026-11-01", employment_status: "left",
                                   started_on: "2026-12-01", left_on: "2026-11-20")
    end
    recorded = as_tenant { OrgGraph::Repository.new.load_person(kim.id) }

    assert_nil recorded.upcoming_leaving
    assert_equal "2026-11-01", recorded.left_on.to_s
  end

  should "keep the upcoming date when a sync reports them pending, since nothing moves a leaver back to a hire" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-07", "pending", started_on: "2026-04-15")

    assert_equal Date.new(2026, 3, 31), person.upcoming_leaving[:left_on]
    assert_raises(RuntimeError) { person.join(**ESPALIA, effective_on: "2026-03-08") }
    assert_equal :applied, apply("2026-03-31")
  end

  should "clear the upcoming date when they are marked as left on another date" do
    sync("2026-03-05", left_on: "2026-03-31")
    as_tenant { @handler.leave(@sam.id, **ESPALIA, effective_on: "2026-03-03") }

    assert_nil person.upcoming_leaving
  end

  should "drop the upcoming date, writing no leaving, when they are marked as left on the date already held" do
    sync("2026-03-05", left_on: "2026-03-31")
    as_tenant do
      OrgGraph::Repository.new.with_person(@sam.id) do |aggregate|
        aggregate.mark_leaving(**ESPALIA, effective_on: "2026-02-28", today: "2026-03-06")

        assert_equal [ [ OrgGraph::Events::UpcomingLeavingDateDropped, "2026-03-06", "marked" ] ],
          aggregate.unpublished_events.map { [ it.class, it.data[:effective_on], it.data[:reason] ] }
      end
    end

    assert_nil person.upcoming_leaving
    assert_equal Date.new(2026, 2, 28), person.left_on
  end

  should "clear the upcoming date when they are forgotten, with no event of its own" do
    sync("2026-03-05", left_on: "2026-03-31")
    as_tenant { @handler.forget_person(@sam.id, effective_on: "2026-03-06", reason: "retention") }

    assert_nil person.upcoming_leaving
    assert_empty events_of(OrgGraph::Events::UpcomingLeavingDateDropped)
    assert_nil apply("2026-03-31")
  end

  context "applying an upcoming date" do
    setup { sync("2026-03-05", left_on: "2026-03-31") }

    should "write nothing before its day" do
      assert_nil apply("2026-03-30")
      assert_equal Date.new(2026, 2, 28), person.left_on
    end

    should "move the leaving on its day, saying when the date was sent" do
      assert_equal :applied, apply("2026-03-31")

      assert_equal Date.new(2026, 3, 31), person.left_on
      assert_nil person.upcoming_leaving
      assert_equal "2026-03-05", events_of(OrgGraph::Events::PersonLeft).last.data[:upcoming_since]
    end

    should "apply a day late on the date it was due" do
      assert_equal :applied, apply("2026-04-02")

      assert_equal Date.new(2026, 3, 31), person.left_on
    end

    should "write nothing a second time" do
      apply("2026-03-31")

      assert_nil apply("2026-04-01")
    end

    should "drop it as refused when its provider no longer supplies their status" do
      aggregate = person

      assert_equal :refused, aggregate.apply_upcoming_leaving(today: "2026-03-31", provider_holds: false)
      assert_equal [ OrgGraph::Events::UpcomingLeavingDateDropped ], aggregate.unpublished_events.map(&:class)
      assert_equal "refused", aggregate.unpublished_events.first.data[:reason]
      assert_nil aggregate.upcoming_leaving
    end

    should "refuse anyone but the system" do
      admin = as_tenant { create(:tenant_user, tenant: @tenant, role: :admin) }
      as_admin = OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil))

      assert_raises(OrgGraph::Authorization::Refused) do
        as_tenant { as_admin.apply_upcoming_leaving(@sam.id, today: Date.new(2026, 3, 31)) }
      end
    end
  end

  should "write the date issue #943 lost: corrected early, then no longer sent" do
    sync("2026-03-05", left_on: "2026-03-31")
    sync("2026-03-10")
    sync("2026-03-20")

    apply("2026-03-31")

    assert_equal Date.new(2026, 3, 31), person.left_on
  end
end
