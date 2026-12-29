# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/projection_replay"

class OrgGraph::Projections::HistoryTest < ActiveSupport::TestCase
  include ProjectionReplayHelpers
  include OlderOrgGraphStreams

  ESPALIA = { provider: "espalia" }.freeze
  SYSTEM = OrgGraph::Authorization::SYSTEM
  START = Time.zone.parse("2026-02-01 09:00")

  setup do
    @tenant = create(:tenant)
    @handler = OrgGraph::CommandHandler.new(actor: SYSTEM)
    @structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)
    @departments, @squads = SecureRandom.uuid_v7, SecureRandom.uuid_v7
    @engineering, @payments, @platform = Array.new(3) { SecureRandom.uuid_v7 }

    travel_to START
    as_tenant do
      @ada, @grace = create_list(:person, 2, tenant: @tenant)
      @structure.define_taxonomy([ { level_id: @departments, name: "Department" }, { level_id: @squads, name: "Squad" } ],
        effective_on: "2026-01-01")
      @structure.create_unit(@engineering, "Engineering", level_id: @departments, effective_on: "2026-01-01")
      @structure.create_unit(@payments, "Payments", level_id: @squads, parent_id: @engineering, effective_on: "2026-01-01")
      @structure.create_unit(@platform, "Platform", level_id: @squads, parent_id: @engineering, effective_on: "2026-01-01")
    end
  end

  def as_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def record(person, **facts)
    as_tenant do
      @handler.record_person(person.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "employed", **facts)
    end
  end

  def later(days = 1) = travel(days.days)

  def move_end(person, unit_id, from:, to:, **named)
    as_tenant do
      Rails.configuration.event_store.publish(
        OrgGraph::Events::MembershipEndMoved.new(data: { person_id: person.id, unit_id:, provider: "espalia", effective_on: to, was_on: from,
                                                         **named },
                                                 metadata: { tenant_id: @tenant.id }),
        stream_name: EventStreamNaming.person_stream(person.id)
      )
    end
  end

  # The periods the Org Graph believed at an instant, as [from, to, value].
  def timeline(subject_id, fact, key: "", known_at: Time.current)
    as_tenant do
      OrgFactPeriod.known_at(known_at).where(subject_id:, fact:, key:).order(:effective_from)
                   .map { |row| [ row.effective_from.iso8601, row.effective_to&.iso8601, row.value ] }
    end
  end

  def value_on(subject_id, fact, on, key: "", known_at: Time.current)
    as_tenant do
      OrgFactPeriod.known_at(known_at).in_effect_on(Date.iso8601(on)).where(subject_id:, fact:, key:).sole.value
    end
  end

  def statuses(person, known_at: Time.current)
    timeline(person.id, "employment_status", known_at:).map { |from, to, value| [ from, to, value["employment_status"] ] }
  end

  def returned_on(person) = as_tenant { OrgGraph::Repository.new.load_person(person.id).returned_on }

  def returns_after_leaving(returned_on, corrected_to)
    record(@ada, started_on: "2025-06-01")
    as_tenant do
      @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
      @handler.return_to_work(@ada.id, **ESPALIA, effective_on: returned_on)
      @handler.return_to_work(@ada.id, **ESPALIA, effective_on: corrected_to)
    end
  end

  def change_start(person, started_on, today:)
    as_tenant { OrgGraph::Repository.new.with_person(person.id) { it.change_start_date(started_on, **ESPALIA, today:) } }
  end

  # A start dated before the leaving, taken after a return; streams written
  # before #1098 hold one, which change_start_date now refuses.
  def take_start_before_leaving(person, started_on)
    as_tenant do
      Rails.configuration.event_store.publish(
        OrgGraph::Events::StartDateChanged.new(data: { person_id: person.id, provider: "espalia", effective_on: started_on, started_on: },
                                               metadata: { tenant_id: @tenant.id }),
        stream_name: EventStreamNaming.person_stream(person.id)
      )
    end
  end

  def started_on(person) = as_tenant { OrgGraph::Repository.new.load_person(person.id).recorded_start.iso8601 }

  # RES stamps each event of one append with its own clock call, so the store's
  # clock is swapped to put a cutoff between two events written together.
  def with_store_clock(*times)
    store = Rails.configuration.event_store
    clock = store.instance_variable_get(:@clock)
    ticks = times.each
    store.instance_variable_set(:@clock, -> { ticks.next })
    yield
  ensure
    store.instance_variable_set(:@clock, clock)
  end

  def start_after_return(returned_on, started_on, corrected_to)
    record(@ada, started_on: "2025-06-01")
    as_tenant do
      @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
      @handler.return_to_work(@ada.id, **ESPALIA, effective_on: returned_on)
    end
    change_start(@ada, started_on, today: returned_on)
    as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: corrected_to) }
  end

  def assert_employed_throughout(person)
    assert_equal [ "employed" ], statuses(person).map(&:last).uniq
    assert_nil statuses(person).last[1]
    assert_folds_as_projected(person)
  end

  def assert_folds_as_projected(person)
    assert_equal statuses(person).map { |from, _, status| [ Date.iso8601(from), status ] },
                 as_tenant { OrgGraph::Repository.new.employment_timeline(person.id) }
  end

  context "person facts" do
    should "hold each fact with its provider, its period and when it was learned" do
      record(@ada, title: "Engineer", level: "L3", manager_id: @grace.id, cost_centre: "R&D", site: "Sydney",
                   fte: 1.0, employment_type: "Full-time")
      later
      as_tenant do
        @structure.set_fact_provider("title", "hibob", effective_on: "2026-03-01")
        @ada.update!(external_id: "ada-1", hris_source: "hibob")
        @handler.apply_facts(@ada.id, provider: "hibob", effective_on: "2026-03-01", title: "Senior Engineer")
      end

      assert_equal [ [ "2026-02-01", "2026-03-01", { "title" => "Engineer" } ],
                     [ "2026-03-01", nil, { "title" => "Senior Engineer" } ] ], timeline(@ada.id, "title")
      assert_equal({ "site" => "Sydney", "country" => nil }, value_on(@ada.id, "site", "2026-02-01"))
      assert_equal({ "fte" => 1.0, "employment_type" => "Full-time" }, value_on(@ada.id, "employment", "2026-02-01"))
      assert_equal({ "manager_id" => @grace.id }, value_on(@ada.id, "manager", "2026-02-01"))

      senior = as_tenant { OrgFactPeriod.current.find_by(subject_id: @ada.id, fact: "title", effective_from: "2026-03-01") }
      assert_equal [ "person", "hibob", START + 1.day ], [ senior.subject_type, senior.provider, senior.learned_at ]
      first = as_tenant { OrgFactPeriod.current.find_by(subject_id: @ada.id, fact: "title", effective_from: "2026-02-01") }
      assert_equal [ "espalia", START + 1.day ], [ first.provider, first.learned_at ]
    end

    should "add rows for a backdated correction and keep what was known before it" do
      record(@ada, title: "Engineer")
      later
      learned_senior = Time.current
      as_tenant { @handler.apply_facts(@ada.id, **ESPALIA, effective_on: "2026-03-01", title: "Senior Engineer") }
      later
      as_tenant { @handler.apply_facts(@ada.id, **ESPALIA, effective_on: "2026-02-15", title: "Lead Engineer") }

      assert_equal [ [ "2026-02-01", "2026-02-15", { "title" => "Engineer" } ],
                     [ "2026-02-15", "2026-03-01", { "title" => "Lead Engineer" } ],
                     [ "2026-03-01", nil, { "title" => "Senior Engineer" } ] ], timeline(@ada.id, "title")
      assert_equal [ [ "2026-02-01", "2026-03-01", { "title" => "Engineer" } ],
                     [ "2026-03-01", nil, { "title" => "Senior Engineer" } ] ],
        timeline(@ada.id, "title", known_at: learned_senior)
      assert_equal({ "title" => "Engineer" }, value_on(@ada.id, "title", "2026-02-20", known_at: learned_senior))
      assert_equal({ "title" => "Lead Engineer" }, value_on(@ada.id, "title", "2026-02-20"))
      assert_equal [ [ "2026-02-01", nil, { "title" => "Engineer" } ] ], timeline(@ada.id, "title", known_at: START)

      superseded = as_tenant { OrgFactPeriod.where(subject_id: @ada.id, fact: "title").where.not(superseded_at: nil) }
      assert_equal [ START + 1.day, START + 2.days ], superseded.map(&:superseded_at).sort
    end

    should "write each event once, however often it is delivered" do
      record(@ada, title: "Engineer")
      event = Rails.configuration.event_store.read.of_type(OrgGraph::Events::PersonRecorded).last

      assert_no_difference(-> { as_tenant { OrgFactPeriod.count } }) { OrgGraph::Projections::History.new.call(event) }
    end

    should "write an event's rows together or not at all" do
      record(@ada, title: "Engineer", level: "L3")
      event = Rails.configuration.event_store.read.of_type(OrgGraph::Events::PersonRecorded).last
      as_tenant { OrgFactPeriod.delete_all }
      insert, calls = OrgFactPeriod.method(:insert_all!), 0
      failing_second = lambda do |*args|
        calls += 1
        raise ActiveRecord::StatementInvalid, "lost connection" if calls == 2

        insert.call(*args)
      end

      OrgFactPeriod.stub(:insert_all!, failing_second) do
        assert_raises(ActiveRecord::StatementInvalid) { OrgGraph::Projections::History.new.call(event) }
      end
      as_tenant { assert_equal 0, OrgFactPeriod.count }

      OrgGraph::Projections::History.new.call(event)
      assert_equal({ "level" => "L3" }, value_on(@ada.id, "level", "2026-02-01"))
    end

    should "keep no event's state on the subscriber that every publishing thread shares" do
      record(@ada, title: "Engineer")
      projection = OrgGraph::Projections::History.new
      as_tenant { OrgFactPeriod.delete_all }
      projection.call(Rails.configuration.event_store.read.of_type(OrgGraph::Events::PersonRecorded).last)

      assert_equal [ [ "2026-02-01", nil, { "title" => "Engineer" } ] ], timeline(@ada.id, "title")
      assert_empty projection.instance_variables
    end
  end

  context "employment" do
    should "begin on the start date the person was recorded with" do
      record(@ada, started_on: "2025-06-01")

      assert_equal [ [ "2025-06-01", nil, "employed" ] ], statuses(@ada)
    end

    should "begin a pending hire's employment on the day they join, and move it with the start date" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "pending",
                                                   started_on: "2026-03-01")
        @handler.join(@ada.id, **ESPALIA, effective_on: "2026-03-01")
      end
      assert_equal [ [ "2026-02-01", "2026-03-01", "pending" ], [ "2026-03-01", nil, "employed" ] ], statuses(@ada)

      later
      as_tenant do
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-03-05", employment_status: "employed",
                                                 started_on: "2026-01-20")
      end
      assert_equal [ [ "2026-01-20", nil, "employed" ] ], statuses(@ada)
    end

    should "end on the leaving date, move its memberships with a corrected date, and restore none on return" do
      record(@ada)
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-05-02", employment_status: "left",
                                                 left_on: "2026-04-15")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-09-01")
      end

      assert_equal [ [ "2026-02-01", "2026-04-16", "employed" ], [ "2026-04-16", "2026-09-01", "left" ],
                     [ "2026-09-01", nil, "employed" ] ], statuses(@ada)
      assert_equal [ [ "2026-02-01", "2026-04-16", { "allocation" => 1.0, "role" => nil } ], [ "2026-04-16", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "leave a returner's employment on their return when the start date held is an earlier spell's" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @ada.update!(hris_source: "hibob", external_id: "hb-ada")
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                         .set_fact_provider("employment_status", "hibob", effective_on: "2026-09-01")
        @handler.sync_person(@ada.id, provider: "hibob", effective_on: "2026-09-01", employment_status: "employed",
                                      started_on: "2025-05-01")
      end

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-09-01", "left" ],
                     [ "2026-09-01", nil, "employed" ] ], statuses(@ada)
      assert_equal "2025-06-01", started_on(@ada)
    end

    should "end a pending hire who drops out on a date before they were recorded" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "pending")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-01-15")
      end

      assert_equal [ [ "2026-01-16", nil, "left" ] ], statuses(@ada)
    end

    should "end a returner's new spell when their second leaving is dated before the return" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-09-01")
        append_leaving_only_older_streams_hold(@ada.id, effective_on: "2026-08-15")
      end

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", nil, "left" ] ], statuses(@ada)
    end

    should "keep a returner's return when a sync corrects their later leaving to a date before it" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-01", employment_status: "left", left_on: "2026-10-31")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-05", employment_status: "left", left_on: "2026-08-15")
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_equal Date.new(2026, 9, 1), person.returned_on
      assert_equal Date.new(2026, 10, 31), person.left_on, "a correction to before the latest return keeps the held leaving"
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-09-01", "left" ],
                     [ "2026-09-01", "2026-11-01", "employed" ], [ "2026-11-01", nil, "left" ] ], statuses(@ada)
    end

    should "date a returner's leaving on the sync's day when the sync dates it before their return" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-01", employment_status: "left", left_on: "2026-08-15")
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_equal Date.new(2026, 11, 1), person.left_on
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-09-01", "left" ],
                     [ "2026-09-01", "2026-11-02", "employed" ], [ "2026-11-02", nil, "left" ] ], statuses(@ada)
    end

    should "date a returner's leaving on the sync's day when the sync dates it the day before their return" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-01", employment_status: "left", left_on: "2026-08-31")
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_equal Date.new(2026, 9, 1), person.returned_on
      assert_equal Date.new(2026, 11, 1), person.left_on
    end

    should "keep a return when a sync repeats the stale leaving date the return followed" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-08-31", employment_status: "left", left_on: "2026-08-31")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-01", employment_status: "left", left_on: "2026-08-31")
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_equal Date.new(2026, 9, 1), person.returned_on
      assert_equal Date.new(2026, 11, 1), person.left_on
      assert_equal [ [ "2025-06-01", "2026-09-01", "employed" ], [ "2026-09-01", "2026-11-02", "employed" ],
                     [ "2026-11-02", nil, "left" ] ], statuses(@ada)
    end

    should "let a sync correct a leaving to before a return that a later leaving replaced" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-08-31")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-05", employment_status: "left", left_on: "2026-04-30")
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_nil person.returned_on
      assert_equal Date.new(2026, 4, 30), person.left_on
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", nil, "left" ] ], statuses(@ada)
    end

    should "ignore a sync's correction to before the leaving a withdrawn return had followed while a membership it ended changed since" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-09-01", allocation: 1.0)
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-08-31")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-05", employment_status: "left", left_on: "2026-04-15")
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_equal Date.new(2026, 8, 31), person.left_on
    end

    should "let a sync correct a leaving to before the leaving a withdrawn return had followed, as a marking may" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-08-31")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-03-01")
        @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-11-05", employment_status: "left", left_on: "2026-04-15")
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_equal Date.new(2026, 4, 15), person.left_on
      assert_equal [ [ "2025-06-01", "2026-04-16", "employed" ], [ "2026-04-16", nil, "left" ] ], statuses(@ada)
    end

    should "cancel a leaving dated ahead when the person returns before it takes effect, keeping what was known before" do
      record(@ada, started_on: "2025-06-01")
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-02-20") }
      later
      before_return = Time.current
      later
      as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-02-03", employment_status: "employed") }

      assert_not as_tenant { OrgGraph::Repository.new.load_person(@ada.id).left? }
      assert_equal [ [ "2025-06-01", "2026-02-03", "employed" ], [ "2026-02-03", nil, "employed" ] ], statuses(@ada)
      assert_equal [ [ "2025-06-01", "2026-02-21", "employed" ], [ "2026-02-21", nil, "left" ] ],
        statuses(@ada, known_at: before_return)
      events = as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).to_a }
      assert_equal [ [ Date.new(2025, 6, 1), "employed" ], [ Date.new(2026, 2, 3), "employed" ] ],
        OrgGraph::Projections::History.employment_status(events)
    end

    should "cancel a leaving recorded with no date when the person returns before the record" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-10", employment_status: "left")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-05")
      end

      assert_equal [ [ "2026-02-05", nil, "employed" ] ], statuses(@ada)
    end

    should "replace a return with the return that follows it, as the person holds" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-09-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-06-01", "left" ],
                     [ "2026-06-01", nil, "employed" ] ], statuses(@ada)
      assert_equal Date.new(2026, 6, 1), returned_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "hold someone employed throughout when their return is corrected to the day they left" do
      returns_after_leaving("2026-08-28", "2026-04-30")

      assert_employed_throughout(@ada)
      assert_equal Date.new(2026, 4, 30), returned_on(@ada)
    end

    should "hold someone away until a later date their return is corrected to" do
      returns_after_leaving("2026-05-01", "2026-05-10")

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-05-10", "left" ],
                     [ "2026-05-10", nil, "employed" ] ], statuses(@ada)
      assert_equal Date.new(2026, 5, 10), returned_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "hold someone employed throughout when a second return is dated before their leaving" do
      returns_after_leaving("2026-08-28", "2026-04-15")

      assert_employed_throughout(@ada)
    end

    should "erase every absence dated after a return, even one a later leaving began" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-08-28")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-27")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-15")
      end

      assert_employed_throughout(@ada)
      assert_equal Date.new(2026, 4, 15), returned_on(@ada)
    end

    should "hold a pending hire employed from a return dated before their record, as the person holds" do
      record(@ada, employment_status: "pending")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-02-10")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-20")
      end

      assert_equal [ [ "2026-01-20", nil, "employed" ] ], statuses(@ada)
      assert_not as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }.left?
      assert_folds_as_projected(@ada)
    end

    should "fold a return read from outside the person's stream onto what that stream holds, not refold the stream" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      as_tenant do
        Rails.configuration.event_store.publish(
          OrgGraph::Events::PersonReturned.new(data: { person_id: @ada.id, provider: "espalia", effective_on: "2026-06-10" },
                                               metadata: { tenant_id: @tenant.id }),
          stream_name: "Elsewhere-#{@ada.id}"
        )
      end

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-06-01", "left" ],
                     [ "2026-06-01", "2026-06-10", "employed" ], [ "2026-06-10", nil, "employed" ] ], statuses(@ada)
    end

    should "never bring back a replaced return when a leaving drops the return that replaced it, in either order" do
      standing = {}
      [ %w[2026-08-01 2026-09-01], %w[2026-09-01 2026-08-01] ].each do |first, second|
        person = as_tenant { create(:person, tenant: @tenant) }
        record(person, started_on: "2025-06-01")
        as_tenant do
          @handler.leave(person.id, **ESPALIA, effective_on: "2026-04-30")
          @handler.return_to_work(person.id, **ESPALIA, effective_on: first)
          @handler.return_to_work(person.id, **ESPALIA, effective_on: second)
          append_leaving_only_older_streams_hold(person.id, effective_on: "2026-08-15")
        end
        held = as_tenant { OrgGraph::Repository.new.load_person(person.id) }

        standing[second] = held.returned_on
        assert_not_includes statuses(person).map(&:first), first, "returns #{first}, then #{second}"
        assert_folds_as_projected(person)
      end

      assert_equal({ "2026-09-01" => nil, "2026-08-01" => Date.new(2026, 8, 1) }, standing)
    end
  end

  context "a return after a leaving the person was recorded with" do
    should "date the absence from a correction made while the return was withdrawn once a later leaving brings it back" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-05-01", employment_status: "left", started_on: "2025-06-01",
                                        left_on: "2026-04-30")
      end
      [ [ :return_to_work, "2026-09-01" ], [ :leave, "2026-08-31" ], [ :leave, "2026-03-31" ], [ :leave, "2026-10-15" ] ].each do |command, on|
        later
        as_tenant { @handler.public_send(command, @ada.id, **ESPALIA, effective_on: on) }
      end

      assert_equal [ [ "2025-06-01", "2026-04-01", "employed" ], [ "2026-04-01", "2026-09-01", "left" ],
                     [ "2026-09-01", "2026-10-16", "employed" ], [ "2026-10-16", nil, "left" ] ], statuses(@ada)
      assert_equal [ [ Date.new(2026, 3, 31), Date.new(2026, 9, 1) ] ], as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }.times_away
      assert_folds_as_projected(@ada)
    end
  end

  context "returns a sync dates out of order" do
    should "keep the return dated before a later leaving and withdraw the one dated after it" do
      record(@ada, started_on: "2025-06-01")
      sync_left = ->(on, left_on) { @handler.sync_person(@ada.id, **ESPALIA, effective_on: on, employment_status: "left", left_on:) }
      [ -> { sync_left.("2026-05-01", "2026-04-30") },
        -> { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-09-01", employment_status: "employed") },
        -> { sync_left.("2026-10-02", "2026-10-01") },
        -> { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-08-01") },
        -> { sync_left.("2026-11-01", "2026-08-15") } ].each do |step|
        later
        as_tenant { step.() }
      end
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      assert_equal Date.new(2026, 8, 1), person.returned_on
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-08-01", "left" ],
                     [ "2026-08-01", "2026-08-16", "employed" ], [ "2026-08-16", nil, "left" ] ], statuses(@ada)
      assert_folds_as_projected(@ada)
    end
  end

  context "returns withdrawn by two leavings in turn" do
    should "drop each leaving that follows a withdrawn return, the later return withdrawn first" do
      record(@ada, started_on: "2025-06-01")
      [ -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-09-29") },
        -> { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-10-09") },
        -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-29") },
        -> { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-11-18") },
        -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-11-17") },
        -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-08") } ].each do |step|
        later
        as_tenant { step.() }
      end

      assert_equal [ [ "2025-06-01", "2026-09-30", "employed" ], [ "2026-09-30", nil, "left" ] ], statuses(@ada)
      assert_folds_as_projected(@ada)
    end
  end

  context "a leaving that follows a return no longer standing" do
    should "pass over a withdrawn return a later return took from the withdrawn list" do
      record(@ada, started_on: "2025-06-01")
      [ -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-09-29") },
        -> { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-10-09") },
        -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-29") },
        -> { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-11-18") },
        -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-11-17") },
        -> { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-12-10") },
        -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-12-09") },
        -> { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-08") } ].each do |step|
        later
        as_tenant { step.() }
      end

      assert_equal [ [ "2025-06-01", "2026-09-30", "employed" ], [ "2026-09-30", nil, "left" ] ], statuses(@ada)
    end
  end

  context "a return a leaving withdrew" do
    setup do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-09-01")
      end
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-08-31") }
    end

    should "date the absence from the leaving the return followed, with no trace of the return" do
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", nil, "left" ] ], statuses(@ada)
      assert_folds_as_projected(@ada)
    end

    should "date the absence from a correction made while the return is withdrawn" do
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-07-31") }

      assert_equal [ [ "2025-06-01", "2026-08-01", "employed" ], [ "2026-08-01", nil, "left" ] ], statuses(@ada)
      assert_folds_as_projected(@ada)
    end

    should "bring the return back once a leaving moves to after it, as learned at that leaving" do
      later
      withdrawn_at = Time.current
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-15") }

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-09-01", "left" ],
                     [ "2026-09-01", "2026-10-16", "employed" ], [ "2026-10-16", nil, "left" ] ], statuses(@ada)
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", nil, "left" ] ], statuses(@ada, known_at: withdrawn_at)
      assert_equal Date.new(2026, 9, 1), returned_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "date the absence from a correction before the leaving the return followed once a later leaving brings the return back" do
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-03-31") }
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-15") }

      assert_equal [ [ "2025-06-01", "2026-04-01", "employed" ], [ "2026-04-01", "2026-09-01", "left" ],
                     [ "2026-09-01", "2026-10-16", "employed" ], [ "2026-10-16", nil, "left" ] ], statuses(@ada)
      assert_equal [ [ Date.new(2026, 3, 31), Date.new(2026, 9, 1) ] ], as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }.times_away
      assert_folds_as_projected(@ada)
    end

    should "keep a correction a restored return took through its withdrawal and return again" do
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-03-31") }
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-15") }
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-08-31") }

      assert_equal [ [ "2025-06-01", "2026-04-01", "employed" ], [ "2026-04-01", nil, "left" ] ], statuses(@ada)
      later
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-10-15") }

      assert_equal [ [ "2025-06-01", "2026-04-01", "employed" ], [ "2026-04-01", "2026-09-01", "left" ],
                     [ "2026-09-01", "2026-10-16", "employed" ], [ "2026-10-16", nil, "left" ] ], statuses(@ada)
      assert_equal [ [ Date.new(2026, 3, 31), Date.new(2026, 9, 1) ] ], as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }.times_away
      assert_folds_as_projected(@ada)
    end

    should "keep the absence from the leaving the return followed once a new return ends it" do
      later
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-10-01") }

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-10-01", "left" ], [ "2026-10-01", nil, "employed" ] ],
                   statuses(@ada)
      assert_folds_as_projected(@ada)
    end

    should "date the absence from an older stream's withdrawing leaving earlier than the one the return followed, then and after a new return" do
      record(@grace, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@grace.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@grace.id, **ESPALIA, effective_on: "2026-09-01")
        append_leaving_only_older_streams_hold(@grace.id, effective_on: "2026-03-31")
      end
      withdrawn = statuses(@grace)
      later
      as_tenant { @handler.return_to_work(@grace.id, **ESPALIA, effective_on: "2026-04-15") }

      assert_equal [ [ "2025-06-01", "2026-04-01", "employed" ], [ "2026-04-01", nil, "left" ] ], withdrawn
      assert_equal [ [ "2025-06-01", "2026-04-01", "employed" ], [ "2026-04-01", "2026-04-15", "left" ], [ "2026-04-15", nil, "employed" ] ],
                   statuses(@grace)
      assert_folds_as_projected(@grace)
    end

    should "keep the absence from the leaving the return followed when another provider repeats the withdrawing date" do
      later
      as_tenant do
        @ada.update_columns(external_id: "bob-ada", hris_source: "hibob")
        @structure.set_fact_provider("employment_status", "hibob", effective_on: Date.current)
        @handler.leave(@ada.id, provider: "hibob", effective_on: "2026-08-31")
      end

      leavings = as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).of_type(OrgGraph::Events::PersonLeft).to_a }
      assert_equal %w[espalia hibob], leavings.last(2).map { it.data[:provider] }
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", nil, "left" ] ], statuses(@ada)
      assert_folds_as_projected(@ada)
    end

    should "rebuild as it folded live when a sync and a marking each move the leaving, in either order" do
      later
      as_tenant { @handler.sync_person(@ada.id, **ESPALIA, effective_on: "2026-10-15", employment_status: "left", left_on: "2026-10-15") }
      record(@grace, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@grace.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@grace.id, **ESPALIA, effective_on: "2026-09-01")
        @handler.sync_person(@grace.id, **ESPALIA, effective_on: "2026-10-01", employment_status: "left", left_on: "2026-10-01")
      end
      later
      as_tenant { @handler.leave(@grace.id, **ESPALIA, effective_on: "2026-08-31") }

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-09-01", "left" ],
                     [ "2026-09-01", "2026-10-16", "employed" ], [ "2026-10-16", nil, "left" ] ], statuses(@ada)
      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", nil, "left" ] ], statuses(@grace)
      before = snapshot_read_models(OrgGraph::Projections::History, @tenant)

      OrgGraph::Projections::History.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::History, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::History, @tenant)
    end
  end

  context "a replay from another event store" do
    should "fold a return that replaces a return from the store it replays" do
      returns_after_leaving("2026-08-01", "2026-09-01")
      folded = statuses(@ada)
      stream = EventStreamNaming.person_stream(@ada.id, tenant: @tenant)
      elsewhere = RubyEventStore::Client.new(repository: RubyEventStore::InMemoryRepository.new)
      elsewhere.append(Rails.configuration.event_store.read.stream(stream).to_a, stream_name: stream)
      Rails.configuration.event_store.delete_stream(stream)

      OrgGraph::Projections::History.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::History, tenant: @tenant, event_store: elsewhere)

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-09-01", "left" ],
                     [ "2026-09-01", nil, "employed" ] ], folded
      assert_equal folded, statuses(@ada)
    end
  end

  context "a corrected return" do
    should "learn the start it settles at the same moment, so no cutoff falls between them" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      change_start(@ada, "2026-05-25", today: "2026-06-01")
      cutoff = Time.zone.parse("2026-02-01 12:00")
      with_store_clock(cutoff - 0.00001, cutoff + 0.000004) do
        as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10") }
      end

      settle = as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).last }
      assert settle.data[:settles_return]
      assert_operator settle.timestamp, :>, cutoff
      assert_equal statuses(@ada), statuses(@ada, known_at: cutoff)
      assert_equal "2026-05-25", statuses(@ada, known_at: cutoff).last.first
    end

    should "learn a settled start written after another event at its own moment" do
      record(@ada, started_on: "2025-06-01")
      returned = as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
        Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).last
      end
      travel 1.hour
      as_tenant { @handler.change_title(@ada.id, "Staff Engineer", **ESPALIA, effective_on: "2026-06-01") }
      travel 1.hour
      settled_at = Time.current
      as_tenant do
        Rails.configuration.event_store.publish(
          OrgGraph::Events::StartDateChanged.new(
            data: { person_id: @ada.id, provider: "espalia", effective_on: "2026-06-01", started_on: "2026-05-25",
                    settles_return: returned.event_id },
            metadata: { tenant_id: @tenant.id }
          ),
          stream_name: EventStreamNaming.person_stream(@ada.id)
        )
      end

      settle = as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).last }
      assert_equal [ settled_at ], as_tenant { OrgFactPeriod.where(learned_by_event_id: settle.event_id).distinct.pluck(:learned_at) }
      assert_equal "2026-06-01", statuses(@ada, known_at: settled_at - 1.second).last.first
      assert_equal "2026-05-25", statuses(@ada).last.first
    end

    should "keep the first spell's start when it cancels a leaving that a start date followed" do
      start_after_return("2026-05-20", "2026-05-15", "2026-05-01")

      assert_employed_throughout(@ada)
      assert_equal "2025-06-01", statuses(@ada).first.first
      assert_equal "2025-06-01", started_on(@ada)
    end

    should "keep the first spell's start when it cancels a leaving held by the record" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-05-01", employment_status: "left",
                                        started_on: "2025-06-01", left_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      change_start(@ada, "2026-05-25", today: "2026-06-01")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-15") }

      assert_employed_throughout(@ada)
      assert_equal "2025-06-01", statuses(@ada).first.first
      assert_equal "2025-06-01", started_on(@ada)
    end

    should "accept a leaving after the first spell's start once the leaving it cancelled is gone" do
      start_after_return("2026-06-01", "2026-05-25", "2026-04-15")

      assert_employed_throughout(@ada)
      assert_equal "2025-06-01", started_on(@ada)
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-10") }
      assert_equal [ "2026-05-11", nil, "left" ], statuses(@ada).last
      assert_equal [ "employed" ], statuses(@ada)[...-1].map(&:last).uniq
      assert_folds_as_projected(@ada)
    end

    should "keep a start date corrected under a return that cancelled the leaving" do
      start_after_return("2026-04-15", "2025-05-01", "2026-04-20")

      assert_employed_throughout(@ada)
      assert_equal "2025-05-01", statuses(@ada).first.first
      assert_equal "2025-05-01", started_on(@ada)
    end

    should "keep the start of the new spell when a later return replaces the one it moved" do
      start_after_return("2026-06-01", "2026-05-25", "2026-06-10")

      assert_equal [ [ "2025-06-01", "2026-05-01", "employed" ], [ "2026-05-01", "2026-05-25", "left" ],
                     [ "2026-05-25", nil, "employed" ] ], statuses(@ada)
      assert_equal "2026-05-25", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "start the new spell on an earlier return than the start date it moved" do
      start_after_return("2026-06-01", "2026-05-25", "2026-05-20")

      assert_equal [ "2026-05-20", nil, "employed" ], statuses(@ada).last
      assert_equal "2026-05-20", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "settle the start again for a third return in a row" do
      start_after_return("2026-06-01", "2026-05-25", "2026-06-10")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-05") }

      assert_equal [ "2026-05-25", nil, "employed" ], statuses(@ada).last
      assert_equal "2026-05-25", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "start no later than a return that cancels the leaving" do
      record(@ada, employment_status: "pending", started_on: "2026-03-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-02-10")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-15")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-11")
      end

      assert_equal "2026-02-11", started_on(@ada)
      assert_equal [ "2026-02-11", nil, "employed" ], statuses(@ada).last
      assert_folds_as_projected(@ada)
    end

    should "keep a first spell's start recorded while the person was away when a return cancels the leaving" do
      record(@ada)
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30") }
      change_start(@ada, "2025-01-01", today: "2026-05-01")
      as_tenant do
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-01")
      end

      assert_equal "2025-01-01", started_on(@ada)
      assert_employed_throughout(@ada)
    end

    should "keep a first spell's start corrected under the return that a cancelling return replaces" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      take_start_before_leaving(@ada, "2025-05-01")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-15") }

      assert_equal "2025-05-01", started_on(@ada)
      assert_equal "2025-05-01", statuses(@ada).first.first
      assert_employed_throughout(@ada)
    end

    should "hold the employment the person aggregate settles a start from" do
      folded = lambda do |*events|
        OrgGraph::Projections::History.employment_status(events.map { |type, data| type.new(data: { person_id: @ada.id, provider: "espalia", **data }) })
          .map { |from, status| [ from&.iso8601, status ] }
      end
      recorded = [ OrgGraph::Events::PersonRecorded, { effective_on: "2026-02-01", employment_status: "employed", started_on: "2025-06-01" } ]
      left = [ OrgGraph::Events::PersonLeft, { effective_on: "2026-04-30" } ]
      start = [ OrgGraph::Events::StartDateChanged, { effective_on: "2026-06-01", started_on: "2026-05-15" } ]
      returned = ->(on) { [ OrgGraph::Events::PersonReturned, { effective_on: on } ] }

      assert_equal [ [ "2025-06-01", "employed" ], [ "2026-05-01", "left" ], [ "2026-05-15", "employed" ] ],
                   folded.call(recorded, left, returned.call("2026-06-01"), start)
      assert_equal [ [ "2025-06-01", "employed" ], [ "2026-05-01", "left" ], [ "2026-06-10", "employed" ] ],
                   folded.call(recorded, left, start, returned.call("2026-06-10"))
      assert_equal [ [ "2025-06-01", "employed" ], [ "2026-05-01", "left" ], [ "2026-06-10", "employed" ] ],
                   folded.call(recorded, left, returned.call("2026-06-01"), start, returned.call("2026-06-10"))
      assert_equal [ [ "2025-06-01", "employed" ], [ "2026-05-01", "employed" ] ], folded.call(recorded, left, returned.call("2026-05-01"))
    end

    should "settle a start from the person's own events, with no other read" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      change_start(@ada, "2026-05-25", today: "2026-06-01")
      person = as_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

      Rails.configuration.event_store.stub(:read, -> { raise "read the event store" }) do
        OrgFactPeriod.stub(:current, -> { raise "read org_fact_periods" }) do
          person.return_to_work(**ESPALIA, effective_on: "2026-06-10")
        end
      end

      settle = person.unpublished_events.to_a.last
      assert_equal "2026-05-25", settle.data[:started_on]
      assert settle.data[:settles_return]
    end

    should "name in plain words every fact that can stop a return from moving" do
      counted = OrgGraph::PersonAggregate::FACT_CHANGES + OrgGraph::MembershipFold::EVENTS

      assert_equal counted.map(&:name).sort, OrgGraph::PersonAggregate::FACT_NOUNS.keys.map(&:name).sort
    end

    should "keep the provider that set the start when it writes the same start again" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-05-25", provider: "hibob", today: "2026-06-01") }
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10")
      end

      settled = as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id))
                                                         .of_type(OrgGraph::Events::StartDateChanged).to_a.last }
      assert_equal "hibob", settled.data[:provider]
      assert_equal "hibob", as_tenant { OrgFactPeriod.where(subject_id: @ada.id, fact: "employment_status", superseded_at: nil)
                                                       .order(:effective_from).last.provider }
    end

    should "show a written-again start nowhere but History" do
      [ OrgGraph::Projections::FactAges, OrgGraph::Projections::UnitActivity, OrgGraph::Projections::PeopleColumns,
        OrgGraph::Projections::Members, OrgGraph::Projections::Leavers ].each do |projection|
        assert_not_includes projection.handled_events, OrgGraph::Events::StartDateChanged, projection.name
      end
    end

    should "write no start date when no start was recorded under the return it replaces" do
      returns_after_leaving("2026-06-01", "2026-06-10")

      assert_equal 0, as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id))
                                                                     .of_type(OrgGraph::Events::StartDateChanged).count }
      assert_equal "2025-06-01", started_on(@ada)
    end

    should "refuse a later return that would leave a membership set under the return it replaces in an absence" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "left")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-02")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-02", allocation: 0.5)
        @handler.set_membership(@ada.id, @platform, **ESPALIA, effective_on: "2026-02-05", allocation: 0.5)
      end
      held = statuses(@ada)

      error = assert_raises(RuntimeError) { as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01") } }

      assert_equal "Can't move the return to 2026-03-01: a membership on 2026-02-02 was recorded under the return it replaces, so the latest return date is 2026-02-02",
                   error.message
      assert_equal held, statuses(@ada)
      assert_equal "2026-02-02", returned_on(@ada).iso8601
    end

    should "accept a later return when every fact under the return it replaces stays in employment" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "left")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-02")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-03-05", allocation: 0.5)
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
      end

      assert_equal "2026-03-01", returned_on(@ada).iso8601
      assert_folds_as_projected(@ada)
    end

    should "accept a later return when the new spell's start keeps a fact under the return it replaces in employment" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      change_start(@ada, "2026-05-25", today: "2026-06-01")
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-06-02", allocation: 0.5)
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10")
      end

      assert_equal [ "2026-05-25", nil, "employed" ], statuses(@ada).last
      assert_folds_as_projected(@ada)
    end

    should "refuse a later return over a fact between the return and its correction" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-06-02", allocation: 0.5)
      end

      error = assert_raises(RuntimeError) { as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10") } }

      assert_equal "Can't move the return to 2026-06-10: a membership on 2026-06-02 was recorded under the return it replaces, so the latest return date is 2026-06-02",
                   error.message
      assert_equal "2026-06-01", returned_on(@ada).iso8601
    end

    should "accept a later return over a fact History already read before the new spell's recorded start" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      change_start(@ada, "2026-06-05", today: "2026-06-05")
      assert_equal "2026-06-05", started_on(@ada)
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-06-02", allocation: 0.5)
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10")
      end

      assert_equal [ "2026-06-10", "2026-06-05" ], [ returned_on(@ada).iso8601, started_on(@ada) ]
      assert_folds_as_projected(@ada)
    end

    should "refuse a later return over a fact in the absence an earlier-dated return left standing" do
      record(@ada, started_on: "2026-01-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-01-21")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-03")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-03-26")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-01")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-13", allocation: 0.5)
      end

      error = assert_raises(RuntimeError) { as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-15") } }

      assert_equal "Can't move the return to 2026-02-15: a membership on 2026-02-13 was recorded under the return it replaces",
                   error.message
    end

    should "accept a later return that still cancels the leaving over a fact under the return it replaces" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-20")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-04-25", allocation: 0.5)
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-01")
      end

      assert_employed_throughout(@ada)
      assert_folds_as_projected(@ada)
    end

    should "refuse a third return that would leave a membership set under the first in an absence" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-01", employment_status: "left")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-02")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-03-05", allocation: 0.5)
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
      end

      error = assert_raises(RuntimeError) { as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-10") } }

      assert_equal "Can't move the return to 2026-03-10: a membership on 2026-03-05 was recorded under the return it replaces, so the latest return date is 2026-03-05",
                   error.message
    end

    should "start the new spell on a start date recorded after a leaving with no date" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-10", employment_status: "left")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-09")
      end
      change_start(@ada, "2026-02-28", today: "2026-04-09")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-22") }

      assert_equal [ "2026-02-28", nil, "employed" ], statuses(@ada).last
      assert_equal "2026-02-28", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "start no later than a corrected return after a leaving with no date" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-02-10", employment_status: "left", started_on: "2026-01-11")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-05")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-08")
      end

      assert_equal [ "2026-01-08", nil, "employed" ], statuses(@ada).last
      assert_equal "2026-01-08", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "sort a start against the leaving as corrected since the start was recorded" do
      record(@ada, started_on: "2025-06-01")
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30") }
      change_start(@ada, "2026-05-15", today: "2026-05-15")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-31")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end

      assert_equal "2026-05-15", statuses(@ada).first.first
      assert_equal "2026-05-15", started_on(@ada)
      assert_employed_throughout(@ada)
    end

    should "keep a start recorded while the person was away when the leaving moves earlier" do
      record(@ada, started_on: "2025-06-01")
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30") }
      change_start(@ada, "2026-05-15", today: "2026-05-15")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-15")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end

      assert_equal "2026-05-15", started_on(@ada)
      assert_equal [ "2026-05-15", nil, "employed" ], statuses(@ada).last
      assert_folds_as_projected(@ada)
    end

    should "keep the first spell's start through a start recorded while a return cancelled the leaving" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-15")
      end
      change_start(@ada, "2026-05-20", today: "2026-05-20")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10") }
      assert_equal "2026-05-20", started_on(@ada)

      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-20") }

      assert_equal "2025-06-01", statuses(@ada).first.first
      assert_equal "2025-06-01", started_on(@ada)
      assert_employed_throughout(@ada)
    end

    should "accept moving a return off the leaving date over a fact on that date" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.change_title(@ada.id, "Engineer", **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-01")
      end

      assert_equal "2026-05-01", returned_on(@ada).iso8601
      assert_employed_throughout(@ada)
    end

    should "write nothing when an HRIS resends a start from before a time away a corrected return settled" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-02-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-01-15", provider: "hibob", today: "2026-04-01") }
      end

      assert_equal "2026-01-01", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "refuse a start from before a time away once a corrected return settled the start" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-02-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
      end

      error = assert_raises(RuntimeError) { change_start(@ada, "2026-01-15", today: "2026-04-01") }
      assert_equal "Can't change the start date to 2026-01-15: it comes before their time away from 2026-02-02", error.message
    end

    should "write nothing when an HRIS resends a start from after a return it corrected" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-10")
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-05-20", provider: "hibob", today: "2026-05-21") }
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-12")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-05-14", allocation: 1.0)
        OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2026-05-20", provider: "hibob", today: "2026-05-22") }
      end

      assert_equal "2026-05-12", started_on(@ada)
      assert_equal "employed", value_on(@ada.id, "employment_status", "2026-05-14")["employment_status"]
    end

    should "refuse a start from after a return once it is corrected" do
      returns_after_leaving("2026-05-10", "2026-05-12")

      error = assert_raises(RuntimeError) { change_start(@ada, "2026-05-20", today: "2026-05-21") }
      assert_equal "Can't change the start date to 2026-05-20: it comes after their return on 2026-05-12, so correct the return instead",
                   error.message
    end

    should "refuse a start that would put a fact recorded under a corrected return before employment" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-02-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-01-15", allocation: 1.0)
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-01")
      end

      error = assert_raises(RuntimeError) { change_start(@ada, "2026-01-20", today: "2026-04-01") }
      assert_equal "Can't change the start date to 2026-01-20: a membership on 2026-01-15 was recorded under the return", error.message
    end

    should "accept a later return over a membership end the system has since moved" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-01-10")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-20")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-01-01", allocation: 1.0)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-01-25")
        OrgGraph::Repository.new.with_person(@ada.id) { it.cap_membership_end(@payments, on: "2026-01-10", capped_by_id: SecureRandom.uuid_v7) }
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-01")
      end

      assert_equal "2026-02-01", returned_on(@ada).iso8601
      assert_folds_as_projected(@ada)
    end

    should "refuse a later return past a membership end the system moved to another day under the return" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-01-10")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-20")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-01-01", allocation: 1.0)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-01-28")
        OrgGraph::Repository.new.with_person(@ada.id) { it.cap_membership_end(@payments, on: "2026-01-25", capped_by_id: SecureRandom.uuid_v7) }
      end

      error = assert_raises(RuntimeError) { as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-01") } }

      assert_equal "Can't move the return to 2026-02-01: the end of a membership on 2026-01-25 was recorded under the return it replaces, so the latest return date is 2026-01-25",
                   error.message
    end

    should "keep the provider History records on the start a cancelling return goes back to" do
      as_tenant do
        [ -> { it.record(@ada.id, provider: "hibob", effective_on: "2026-01-01", employment_status: "employed") },
          -> { it.leave(**ESPALIA, effective_on: "2026-03-01") },
          -> { it.return_to_work(**ESPALIA, effective_on: "2026-03-10") },
          -> { it.change_start_date("2026-03-05", provider: "hibob", today: "2026-03-11") },
          -> { it.return_to_work(**ESPALIA, effective_on: "2026-03-02") } ].each { |step| OrgGraph::Repository.new.with_person(@ada.id, &step) }
      end

      settle = Rails.configuration.event_store.read.of_type(OrgGraph::Events::StartDateChanged).to_a.reverse.find { it.data[:settles_return] }
      assert_equal [ "2026-01-01", "hibob" ], settle.data.values_at(:started_on, :provider)
      assert_folds_as_projected(@ada)
    end

    should "accept a later return over a membership changed back on its own date" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-01-10")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-20")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-01-25", allocation: 1.0)
        OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back(OrgUnitActivity.for_unit(@payments).first)
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-30")
      end

      assert_equal "2026-01-30", returned_on(@ada).iso8601
      assert_empty timeline(@ada.id, "membership", key: @payments)
      assert_folds_as_projected(@ada)
    end

    should "refuse a return whose settle would move the start past a fact under the return it replaces" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-02-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
        @handler.change_title(@ada.id, "Engineer", **ESPALIA, effective_on: "2026-01-01")
      end
      take_start_before_leaving(@ada, "2026-02-01")

      error = assert_raises(RuntimeError) do
        as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-02-01") }
      end

      assert_equal "Can't move the return to 2026-02-01: a title change on 2026-01-01 was recorded under the return it replaces", error.message
      assert_equal "2026-03-01", returned_on(@ada).iso8601
    end

    should "start a cancelling return's spell where History reads it when an earlier absence still stands" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-01-01", employment_status: "left",
                                        started_on: "2026-01-01", left_on: "2026-02-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-03-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-01-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-03-01")
      end

      assert_equal [ "2026-03-01", nil, "employed" ], statuses(@ada).last
      assert_equal "2026-03-01", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "start the new spell on a start dated after a return that followed a leaving with no date" do
      as_tenant do
        @handler.record_person(@ada.id, **ESPALIA, effective_on: "2026-03-01", employment_status: "left", started_on: "2026-01-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      change_start(@ada, "2026-06-05", today: "2026-06-05")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-07-01") }

      assert_equal [ "2026-06-05", nil, "employed" ], statuses(@ada).last
      assert_equal "2026-06-05", started_on(@ada)
      assert_folds_as_projected(@ada)
    end

    should "go back to the start History reads when a return cancels a leaving that no start preceded" do
      record(@ada)
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
      end
      change_start(@ada, "2026-05-25", today: "2026-06-01")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-04-15") }

      assert_equal "2026-02-01", started_on(@ada)
      assert_employed_throughout(@ada)
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-05-10") }
      assert_equal "left", statuses(@ada).last.last
    end

    should "start the new spell on a start date recorded while the person was away" do
      record(@ada, started_on: "2025-06-01")
      as_tenant { @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30") }
      change_start(@ada, "2026-06-01", today: "2026-06-01")
      as_tenant do
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-01")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10")
      end

      assert_equal "2026-06-01", started_on(@ada)
      assert_equal [ "2026-06-01", nil, "employed" ], statuses(@ada).last
      assert_folds_as_projected(@ada)
    end

    should "keep the provider that set the start before the leaving when a return cancels it" do
      record(@ada, started_on: "2025-06-01")
      as_tenant { OrgGraph::Repository.new.with_person(@ada.id) { it.change_start_date("2025-05-01", provider: "hibob", today: "2026-02-02") } }
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-20")
      end
      change_start(@ada, "2026-05-15", today: "2026-05-20")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-01") }

      settled = as_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id))
                                                         .of_type(OrgGraph::Events::StartDateChanged).to_a.last }
      assert_equal [ "2025-05-01", "hibob" ], settled.data.values_at(:started_on, :provider)
      assert_equal "2025-05-01", started_on(@ada)
    end

    should "start the new spell on a start date corrected under a return that cancelled the leaving" do
      record(@ada, started_on: "2025-06-01")
      as_tenant do
        @handler.leave(@ada.id, **ESPALIA, effective_on: "2026-04-30")
        @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-05-01")
      end
      change_start(@ada, "2026-05-15", today: "2026-05-20")
      as_tenant { @handler.return_to_work(@ada.id, **ESPALIA, effective_on: "2026-06-10") }

      assert_equal "2026-05-15", started_on(@ada)
      assert_equal [ "2026-05-15", nil, "employed" ], statuses(@ada).last
      assert_folds_as_projected(@ada)
    end
  end

  context "memberships" do
    setup { record(@ada) }

    should "leave one unit and join the other on the date of a move, keeping the terms" do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 0.5, role: "Lead")
        @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-03-01")
      end

      assert_equal [ [ "2026-02-01", "2026-03-01", { "allocation" => 0.5, "role" => "Lead" } ], [ "2026-03-01", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
      assert_equal [ [ "2026-03-01", nil, { "allocation" => 0.5, "role" => "Lead" } ] ],
        timeline(@ada.id, "membership", key: @platform)
    end

    should "split a membership's periods for a backdated change of terms" do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-05-31")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-01", allocation: 0.5)
      end

      assert_equal [ [ "2026-02-01", "2026-06-01", { "allocation" => 1.0, "role" => nil } ],
                     [ "2026-06-01", "2026-07-01", nil ],
                     [ "2026-07-01", nil, { "allocation" => 0.5, "role" => nil } ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "show a period that begins on the day the one before it ended for its whole length" do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 0.5)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-20")
      end

      assert_equal [ [ "2026-02-01", "2026-07-10", { "allocation" => 1.0, "role" => nil } ],
                     [ "2026-07-10", "2026-07-21", { "allocation" => 0.5, "role" => nil } ],
                     [ "2026-07-21", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "show a period moved back onto the day the one before it ended for its whole length" do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-20", allocation: 0.5)
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 0.5)
      end

      assert_equal [ [ "2026-02-01", "2026-07-10", { "allocation" => 1.0, "role" => nil } ],
                     [ "2026-07-10", "2026-07-20", { "allocation" => 0.5, "role" => nil } ],
                     [ "2026-07-20", nil, { "allocation" => 0.5, "role" => nil } ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "show a period that a move begins on the day the one before it ended for its whole length" do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.set_membership(@ada.id, @platform, **ESPALIA, effective_on: "2026-02-01", allocation: 0.5)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
        @handler.move_membership(@ada.id, @platform, @payments, effective_on: "2026-07-10")
      end

      assert_equal [ [ "2026-02-01", "2026-07-10", { "allocation" => 1.0, "role" => nil } ],
                     [ "2026-07-10", nil, { "allocation" => 0.5, "role" => nil } ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "end a period changed back on the day it began on the day the one before it ended" do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 0.5)
        rejoin = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id))
                      .of_type(OrgGraph::Events::MembershipSet).to_a.last
        OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back(OrgUnitActivity.find_by!(event_id: rejoin.event_id))
      end

      assert_equal [ [ "2026-02-01", "2026-07-11", { "allocation" => 1.0, "role" => nil } ], [ "2026-07-11", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "withdraw a membership changed back on its own date, as a change learned at the change-back" do
      as_tenant { @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0) }
      learned_set = Time.current
      later
      as_tenant { OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back(OrgUnitActivity.for_unit(@payments).first) }

      assert_empty timeline(@ada.id, "membership", key: @payments)
      assert_equal [ [ "2026-02-01", nil, { "allocation" => 1.0, "role" => nil } ] ],
        timeline(@ada.id, "membership", key: @payments, known_at: learned_set)
    end

    should "keep a change dated later than the change it changes back" do
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        OrgGraph::ChangeBackHandler.new(actor: SYSTEM)
                                   .change_back(OrgUnitActivity.for_unit(@payments).first, effective_on: "2026-03-01")
      end

      assert_equal [ [ "2026-02-01", "2026-03-02", { "allocation" => 1.0, "role" => nil } ], [ "2026-03-02", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
    end
  end

  context "structure" do
    should "hold a unit's name, parent, level and retirement, and the succession that replaced it" do
      billing, succession = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      as_tenant do
        @structure.rename_unit(@payments, "Payments Core", effective_on: "2026-02-01")
        @structure.create_unit(billing, "Billing", level_id: @squads, parent_id: @engineering, effective_on: "2026-03-01")
        @structure.record_succession(succession, predecessor_ids: [ @payments ], successor_ids: [ billing ],
                                                 effective_on: "2026-03-31", retire_predecessors: true)
      end

      assert_equal [ [ "2026-01-01", "2026-02-01", { "name" => "Payments" } ],
                     [ "2026-02-01", nil, { "name" => "Payments Core" } ] ], timeline(@payments, "name")
      assert_equal({ "parent_id" => @engineering }, value_on(@payments, "parent", "2026-02-01"))
      assert_equal({ "level_id" => @squads }, value_on(@payments, "level", "2026-02-01"))
      assert_equal [ [ "2026-01-01", "2026-04-01", { "status" => "live" } ],
                     [ "2026-04-01", nil, { "status" => "retired", "succession_id" => succession, "successor_ids" => [ billing ] } ] ],
        timeline(@payments, "status")
      assert_equal [ [ "2026-03-31", nil, { "predecessor_ids" => [ @payments ], "successor_ids" => [ billing ] } ] ],
        timeline(succession, "succession")
    end

    should "change a unit's type from the date it changed" do
      crews = SecureRandom.uuid_v7
      as_tenant do
        @structure.add_level(crews, "Crew", parent_ids: [ @departments ], top: false, effective_on: "2026-01-01")
        @structure.change_unit_kind(@payments, crews, effective_on: "2026-01-20")
      end

      assert_equal [ [ "2026-01-01", "2026-01-20", { "level_id" => @squads } ],
                     [ "2026-01-20", nil, { "level_id" => crews } ] ], timeline(@payments, "level")
    end

    should "move a unit beneath another parent from the date it moved" do
      squad = SecureRandom.uuid_v7
      as_tenant do
        @structure.create_unit(squad, "Ledger", level_id: @squads, parent_id: @engineering, effective_on: "2026-01-01")
        other = SecureRandom.uuid_v7
        @structure.create_unit(other, "Finance", level_id: @departments, effective_on: "2026-01-01")
        @structure.move_unit(squad, other, effective_on: "2026-02-15")
        @other = other
      end

      assert_equal [ [ "2026-01-01", "2026-02-15", { "parent_id" => @engineering } ],
                     [ "2026-02-15", nil, { "parent_id" => @other } ] ], timeline(squad, "parent")
    end

    should "hold each owner of a unit from the day they were added to their last day" do
      as_tenant do
        @structure.add_unit_owner(@payments, @ada.id, effective_on: "2026-02-01")
        @structure.add_unit_owner(@payments, @grace.id, effective_on: "2026-02-01")
        @structure.remove_unit_owner(@payments, @ada.id, effective_on: "2026-03-31")
      end

      assert_equal [ [ "2026-02-01", "2026-04-01", { "owner" => true } ], [ "2026-04-01", nil, nil ] ],
        timeline(@payments, "owner", key: @ada.id)
      assert_equal [ [ "2026-02-01", nil, { "owner" => true } ] ], timeline(@payments, "owner", key: @grace.id)
    end

    should "hold each kind of unit's name, place, provider and removal" do
      guild = SecureRandom.uuid_v7
      travel_to Time.zone.parse("2026-04-02 09:00")
      as_tenant do
        @structure.add_level(guild, "Guild", effective_on: "2026-02-01")
        @structure.define_taxonomy([ { level_id: guild, name: "Guild" }, { level_id: @departments, name: "Department" },
                                     { level_id: @squads, name: "Squad" } ], effective_on: "2026-03-01")
        @structure.set_level_provider(guild, "hibob", effective_on: "2026-03-15", field: "work.guild")
        @structure.hand_back_level(guild, effective_on: "2026-04-01")
        @structure.remove_level(guild, effective_on: "2026-04-01")
      end

      assert_equal [ [ "2026-01-01", "2026-03-01", { "name" => "Department", "position" => 0, "provider" => "espalia" } ],
                     [ "2026-03-01", "2026-04-01", { "name" => "Department", "position" => 1, "provider" => "espalia" } ],
                     [ "2026-04-01", nil, { "name" => "Department", "position" => 0, "provider" => "espalia" } ] ],
        timeline(@departments, "kind")
      assert_equal [ [ "2026-01-01", "2026-03-01", { "name" => "Squad", "position" => 1, "provider" => "espalia" } ],
                     [ "2026-03-01", "2026-04-01", { "name" => "Squad", "position" => 2, "provider" => "espalia" } ],
                     [ "2026-04-01", nil, { "name" => "Squad", "position" => 1, "provider" => "espalia" } ] ], timeline(@squads, "kind")
      assert_equal [ [ "2026-02-01", "2026-03-01", { "name" => "Guild", "position" => 2, "provider" => "espalia" } ],
                     [ "2026-03-01", "2026-03-15", { "name" => "Guild", "position" => 0, "provider" => "espalia" } ],
                     [ "2026-03-15", "2026-04-01", { "name" => "Guild", "position" => 0, "provider" => "hibob" } ],
                     [ "2026-04-01", nil, nil ] ], timeline(guild, "kind")
    end

    should "hold the rules a kind states, and let event order decide when its dates run backwards" do
      levels = [ { level_id: @departments, name: "Department", parent_level_ids: [], top: true },
                 { level_id: @squads, name: "Squad", parent_level_ids: [ @departments, @squads ], top: false } ]
      as_tenant do
        Rails.configuration.event_store.publish(
          OrgGraph::Events::TaxonomyDefined.new(data: { levels:, previous_levels: [], effective_on: "2025-12-01", defined_by_id: nil },
                                                metadata: { tenant_id: @tenant.id }),
          stream_name: EventStreamNaming.org_structure_stream
        )
      end

      assert_equal [ [ "2026-01-01", nil, { "name" => "Squad", "position" => 1, "provider" => "espalia",
                                             "parent_level_ids" => [ @departments, @squads ], "top" => false } ] ],
        timeline(@squads, "kind")
    end
    should "name the declaring unit on a kind of its structure, and leave the top structure's kinds alone" do
      group = SecureRandom.uuid_v7
      declaring = SecureRandom.uuid_v7
      as_tenant do
        Rails.configuration.event_store.publish(
          OrgGraph::Events::TaxonomyDefined.new(data: { levels: [ { level_id: group, name: "Group", parent_level_ids: [], top: true } ],
                                                        previous_levels: [], effective_on: "2026-02-01", structure_unit_id: declaring },
                                                metadata: { tenant_id: @tenant.id }),
          stream_name: EventStreamNaming.org_structure_stream
        )
      end

      assert_equal [ [ "2026-02-01", nil, { "name" => "Group", "position" => 0, "provider" => "espalia", "parent_level_ids" => [],
                                             "top" => true, "structure_unit_id" => declaring } ] ], timeline(group, "kind")
      assert_equal [ [ "2026-01-01", nil, { "name" => "Squad", "position" => 1, "provider" => "espalia" } ] ], timeline(@squads, "kind")
    end
  end

  context "a membership end that moves" do
    setup do
      record(@grace)
      as_tenant do
        @handler.set_membership(@grace.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.leave(@grace.id, **ESPALIA, effective_on: "2026-04-30")
      end
    end

    should "end the membership on its new last day, later or earlier" do
      move_end(@grace, @payments, from: "2026-04-30", to: "2026-05-31")
      assert_equal [ [ "2026-02-01", "2026-06-01", { "allocation" => 1.0, "role" => nil } ], [ "2026-06-01", nil, nil ] ],
                   timeline(@grace.id, "membership", key: @payments)

      move_end(@grace, @payments, from: "2026-05-31", to: "2026-03-31")
      assert_equal [ [ "2026-02-01", "2026-04-01", { "allocation" => 1.0, "role" => nil } ], [ "2026-04-01", nil, nil ] ],
                   timeline(@grace.id, "membership", key: @payments)
    end

    should "keep what it believed before the move" do
      before = Time.current
      later
      move_end(@grace, @payments, from: "2026-04-30", to: "2026-05-31")

      assert_equal [ [ "2026-02-01", "2026-05-01", { "allocation" => 1.0, "role" => nil } ], [ "2026-05-01", nil, nil ] ],
                   timeline(@grace.id, "membership", key: @payments, known_at: before)
    end
  end

  context "two periods of a unit that end on one day" do
    setup do
      record(@ada)
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 0.5)
        @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
      end
      @first, @second = as_tenant do
        Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id))
             .of_type(OrgGraph::Events::MembershipSet).to_a.map(&:event_id)
      end
    end

    should "move the earlier period's end alone when the end move names it" do
      move_end(@ada, @payments, from: "2026-07-10", to: "2026-07-05", period_entered_by: @first)

      assert_equal [ [ "2026-02-01", "2026-07-06", { "allocation" => 1.0, "role" => nil } ], [ "2026-07-06", "2026-07-10", nil ],
                     [ "2026-07-10", "2026-07-11", { "allocation" => 0.5, "role" => nil } ], [ "2026-07-11", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "move the later period's end alone when the end move names it" do
      move_end(@ada, @payments, from: "2026-07-10", to: "2026-07-15", period_entered_by: @second)

      assert_equal [ [ "2026-02-01", "2026-07-10", { "allocation" => 1.0, "role" => nil } ],
                     [ "2026-07-10", "2026-07-16", { "allocation" => 0.5, "role" => nil } ], [ "2026-07-16", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
    end

    should "give an earlier period's new end way to a later period that begins the day after it" do
      move_end(@ada, @payments, from: "2026-07-10", to: "2026-07-09", period_entered_by: @first)

      assert_equal [ [ "2026-02-01", "2026-07-10", { "allocation" => 1.0, "role" => nil } ],
                     [ "2026-07-10", "2026-07-11", { "allocation" => 0.5, "role" => nil } ], [ "2026-07-11", nil, nil ] ],
        timeline(@ada.id, "membership", key: @payments)
    end
  end

  should "move the later period's end when an end move names the withdrawal of a withdrawal that brought it back" do
    record(@ada)
    sets = lambda do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).to_a.last.event_id
    end
    brought_back = as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
      @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
      @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 0.5)
      @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", changed_back_id: sets.call)
      @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 0.5, changed_back_id: sets.call)
      sets.call.tap { @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10") }
    end
    move_end(@ada, @payments, from: "2026-07-10", to: "2026-07-15", period_entered_by: brought_back)

    assert_equal [ [ "2026-02-01", "2026-07-10", { "allocation" => 1.0, "role" => nil } ],
                   [ "2026-07-10", "2026-07-16", { "allocation" => 0.5, "role" => nil } ], [ "2026-07-16", nil, nil ] ],
      timeline(@ada.id, "membership", key: @payments)
  end

  should "end a capped period that began on the day a one-day period began and ended" do
    record(@ada)
    as_tenant do
      @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 1.0)
      @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10")
      @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-10", allocation: 0.5)
      @handler.end_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-07-20")
    end
    later = as_tenant do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@ada.id)).of_type(OrgGraph::Events::MembershipSet).to_a.last
    end
    move_end(@ada, @payments, from: "2026-07-20", to: "2026-07-10", period_entered_by: later.event_id)

    assert_equal [ [ "2026-07-10", "2026-07-11", { "allocation" => 0.5, "role" => nil } ], [ "2026-07-11", nil, nil ] ],
                 timeline(@ada.id, "membership", key: @payments)
  end

  context "rebuild contract" do
    should "reset! + replay produce identical read-model state" do
      record(@ada, title: "Engineer", started_on: "2025-06-01")
      record(@grace)
      later
      as_tenant do
        @handler.set_membership(@ada.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        @handler.apply_facts(@ada.id, **ESPALIA, effective_on: "2026-03-01", title: "Senior Engineer")
        @handler.move_membership(@ada.id, @payments, @platform, effective_on: "2026-03-01")
      end
      later
      as_tenant do
        @handler.apply_facts(@ada.id, **ESPALIA, effective_on: "2026-02-15", title: "Lead Engineer")
        @handler.set_membership(@grace.id, @payments, **ESPALIA, effective_on: "2026-02-01", allocation: 1.0)
        OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back(OrgUnitActivity.for_unit(@payments).first)
        @handler.leave(@grace.id, **ESPALIA, effective_on: "2026-04-30")
      end
      move_end(@grace, @payments, from: "2026-04-30", to: "2026-05-15")
      as_tenant do
        @structure.rename_unit(@platform, "Platform Core", effective_on: "2026-01-15")
        @structure.add_unit_owner(@platform, @ada.id, effective_on: "2026-02-01")
        guild = SecureRandom.uuid_v7
        @structure.add_level(guild, "Guild", effective_on: "2026-02-01")
        @structure.define_taxonomy([ { level_id: guild, name: "Guild" }, { level_id: @departments, name: "Department" },
                                     { level_id: @squads, name: "Squad" } ], effective_on: "2026-02-01")
        @structure.set_level_provider(guild, "hibob", effective_on: "2026-02-01", field: "work.guild")
      end

      before = snapshot_read_models(OrgGraph::Projections::History, @tenant)
      assert_operator before[:fact_periods].count { it["superseded_at"] }, :>, 0

      OrgGraph::Projections::History.reset!(tenant: @tenant)
      as_tenant { assert_equal 0, OrgFactPeriod.count }
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::History, tenant: @tenant)

      assert_equal before, snapshot_read_models(OrgGraph::Projections::History, @tenant)
    end
  end
end
