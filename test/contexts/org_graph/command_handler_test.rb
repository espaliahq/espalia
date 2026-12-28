# frozen_string_literal: true

require "test_helper"

class OrgGraph::CommandHandlerTest < ActiveSupport::TestCase
  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze
  HELD_BY_ESPALIA = { provider: "espalia", effective_on: "2026-11-01" }.freeze

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    @person_id = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1").id
    OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  def empty_member_list = OrgGraph::Projections::Members.reset!(tenant: @tenant)

  def sync(on, status, **dates, &) = @handler.sync_person(@person_id, provider: "hibob", effective_on: on, employment_status: status, **dates, &)

  def held(on, status, **dates)
    answer = :not_yielded
    sync(on, status, **dates) { answer = it }
    answer
  end

  def dated_events = stream_events.map { [ it.class, it.data[:effective_on] ] }

  def leaving_state(person_id)
    person = OrgGraph::Repository.new.load_person(person_id)
    [ person.left?, person.recorded_start.to_s, person.left_on.to_s, person.left_before_starting?, person.started?,
      person.leaves_after_start?, OrgLeaver.find_by(person_id:)&.left_on&.iso8601 ]
  end

  def stream_events
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person_id)).to_a
  end

  should "write each command to the person's stream with the tenant in its metadata" do
    @handler.record_person(@person_id, **PROVENANCE, employment_status: "pending", title: "Engineer")
    @handler.join(@person_id, **PROVENANCE)
    @handler.change_employment(@person_id, fte: 0.5, employment_type: "Part time", **PROVENANCE)

    events = stream_events
    assert_equal [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonJoined, OrgGraph::Events::EmploymentChanged ],
      events.map(&:class)
    assert(events.all? { |event| event.metadata[:tenant_id] == @tenant.id })
    assert_in_delta 0.5, events.last.data[:fte]
  end

  should "rebuild the person from their stream, so an unchanged fact writes nothing" do
    manager_id = SecureRandom.uuid_v7
    @handler.record_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer",
      manager_id: manager_id, site: "Sydney", country: "Australia", fte: 1, employment_type: "Permanent")
    @handler.change_title(@person_id, "Senior Engineer", **PROVENANCE)
    @handler.leave(@person_id, **PROVENANCE)

    @handler.change_title(@person_id, "Senior Engineer", **PROVENANCE)
    @handler.change_manager(@person_id, manager_id, **PROVENANCE)
    @handler.change_site(@person_id, site: "Sydney", country: "Australia", **PROVENANCE)
    @handler.change_employment(@person_id, fte: 1, employment_type: "Permanent", **PROVENANCE)
    @handler.leave(@person_id, **PROVENANCE)

    assert_equal 3, stream_events.size
  end

  context "#sync_person" do
    should "read who supplies the facts once, however many it checks" do
      repository = OrgGraph::Repository.new
      reads = 0
      repository.define_singleton_method(:fact_providers) { reads += 1; super() }
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, repository:)

      handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer")
      handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Lead")

      assert_equal 2, reads
    end

    should "record a newcomer with a withheld fact as it arrived, then leave it uncompared once they're recorded" do
      first = @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", site: "Sydney", country: nil, withheld: %w[site])
      repeat = @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", site: "London", country: nil, withheld: %w[site])

      assert_equal [ 1, 0 ], [ first, repeat ]
      assert_equal [ "Sydney", nil ], stream_events.first.data.values_at(:site, :country)
    end

    should "leave every part of a withheld composite fact alone for someone recorded" do
      composite = OrgGraph::StructureAggregate::MAPPABLE_FIELDS.keys.filter_map do |fact|
        keys = OrgGraph::PersonAggregate::FACT_KINDS.select { |_, kind| kind == fact }.keys
        [ fact, keys ] if keys.size > 1
      end
      assert_not_empty composite

      composite.each do |fact, keys|
        person_id = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-#{fact}").id
        @handler.sync_person(person_id, **PROVENANCE, employment_status: "employed", **keys.index_with { "Held" })

        written = @handler.sync_person(person_id, **PROVENANCE, employment_status: "employed", **keys.index_with { nil }, withheld: [ fact ])

        assert_equal 0, written, "a withheld #{fact} was compared"
      end
    end

    should "record a new person, then write only what changed" do
      first = @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer")
      repeat = @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer")
      changed = @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Lead")

      assert_equal [ 1, 0, 1 ], [ first, repeat, changed ]
      assert_equal [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::TitleChanged ], stream_events.map(&:class)
    end

    should "record a leaver once and leave their facts alone after" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", title: "Engineer")

      assert_equal 0, @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", title: "Lead")
      assert_equal "left", stream_events.first.data[:employment_status]
    end

    should "write a leaving once, however many syncs report it" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer")

      left = @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-02", employment_status: "left")
      again = @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-03", employment_status: "left")

      assert_equal [ 1, 0 ], [ left, again ]
      assert_equal "2026-11-02", stream_events.last.data[:effective_on]
    end

    should "write a return before the facts that changed with it" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", title: "Engineer")

      written = @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Lead")

      assert_equal 2, written
      assert_equal [ OrgGraph::Events::PersonReturned, OrgGraph::Events::TitleChanged ], stream_events.drop(1).map(&:class)
    end

    should "record the start date, and a leaver's leaving date, with the person" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2023-01-15", left_on: "2026-12-01")
      other = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-2").id
      @handler.sync_person(other, **PROVENANCE, employment_status: "left", started_on: "2023-01-15", left_on: "2026-10-31")

      assert_equal [ "2023-01-15", nil ], stream_events.first.data.values_at(:started_on, :left_on)
      leaver = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(other)).first
      assert_equal "2026-10-31", leaver.data[:left_on]
    end

    should "keep where a leaving date came from when it first records them, and date one before the start on the sync's day" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", left_on: "2026-10-31", left_on_source: "first_recorded")
      other = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-2").id
      @handler.sync_person(other, **PROVENANCE, employment_status: "left", started_on: "2026-12-01", left_on: "2026-11-15",
                                  left_on_source: "hris_termination_date")

      assert_equal [ "2026-10-31", "first_recorded" ], stream_events.first.data.values_at(:left_on, :left_on_source)
      dropped = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(other)).first
      assert_equal [ "2026-11-01", "first_recorded" ], dropped.data.values_at(:left_on, :left_on_source)
    end

    should "supply a start date the stream lacks, once" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed")

      assert_equal 1, @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2023-01-15")
      assert_equal 0, @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2023-01-15")
      assert_kind_of OrgGraph::Events::StartDateChanged, stream_events.last
    end

    should "keep a future starter pending, then join them on their start date" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-11-20")
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-11-20")
      @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-21", employment_status: "employed", started_on: "2026-11-20")

      assert_equal [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonJoined ], stream_events.map(&:class)
      assert_equal "2026-11-20", stream_events.last.data[:effective_on]
    end

    should "date a leaving by the termination date the provider holds" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed")
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", left_on: "2026-10-31")

      assert_equal [ OrgGraph::Events::PersonLeft, "2026-10-31" ], [ stream_events.last.class, stream_events.last.data[:effective_on] ]
    end

    should "record someone left before their start as leaving on the sync's day, start kept" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", started_on: "2026-12-01", left_on: "2026-11-15")
      other = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-2").id
      @handler.sync_person(other, **PROVENANCE, employment_status: "employed", started_on: "2023-01-15")
      @handler.sync_person(other, **PROVENANCE, employment_status: "left", started_on: "2023-01-15", left_on: "2022-12-31")

      assert_equal [ "left", "2026-12-01", "2026-11-01" ], stream_events.first.data.values_at(:employment_status, :started_on, :left_on)
      leaving = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(other)).last
      assert_equal [ OrgGraph::Events::PersonLeft, "2026-11-01" ], [ leaving.class, leaving.data[:effective_on] ]
    end

    should "leave someone employed on the sync's date when the provider's start is past a later leaving, and correct it once that date arrives" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2025-06-01")
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-12-01")

      assert_equal 2, @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", started_on: "2026-12-10", left_on: "2026-11-15")
      assert_equal 0, @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-02", employment_status: "left",
                                                       started_on: "2026-12-10", left_on: "2026-11-15")
      assert_equal 1, @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-15", employment_status: "left",
                                                       started_on: "2026-12-10", left_on: "2026-11-15")
      assert_equal 0, @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-16", employment_status: "left",
                                                       started_on: "2026-12-10", left_on: "2026-11-15")
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-11-01" ],
                     [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-11-15" ] ], dated_events
    end

    should "correct a leaving held at the sync's date to the provider's date once, on the first sync on or after it" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2025-06-01")
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-12-01")

      assert_equal 2, @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", left_on: "2026-11-15")
      assert_equal 0, @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-02", employment_status: "left", left_on: "2026-11-15")
      assert_equal 1, @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-20", employment_status: "left", left_on: "2026-11-15")
      assert_equal 0, @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-21", employment_status: "left", left_on: "2026-11-15")
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-11-01" ],
                     [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-11-15" ] ],
        stream_events.map { |e| [ e.class, e.data[:effective_on] ] }
    end

    should "leave someone employed on the sync's date when the provider dates the leaving before a start already behind it" do
      other = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-2").id
      [ @person_id, other ].each { @handler.sync_person(it, **PROVENANCE, employment_status: "employed", started_on: "2023-01-15") }

      %w[2026-11-01 2026-11-02].each do |on|
        @handler.sync_person(@person_id, provider: "hibob", effective_on: on, employment_status: "left", left_on: "2022-12-31")
        @handler.sync_person(other, provider: "hibob", effective_on: on, employment_status: "left", started_on: "2023-01-15", left_on: "2022-12-31")
      end

      leavings = [ @person_id, other ].map { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(it)).last }
      assert_equal [ [ OrgGraph::Events::PersonLeft, "2026-11-01" ] ] * 2, leavings.map { [ it.class, it.data[:effective_on] ] }
    end

    should "not compare a leaver's facts or start date while their rehire is pending" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer")
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left")

      assert_equal 0, @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending",
        started_on: "2026-12-01", title: "Lead")
    end

    should "check a leaving against the start date the same sync corrects" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2026-11-10")

      @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-05", employment_status: "left", started_on: "2026-11-01", left_on: "2026-11-05")

      assert_equal [ [ OrgGraph::Events::StartDateChanged, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-11-05" ] ],
        stream_events.drop(1).map { |e| [ e.class, e.data[:effective_on] ] }
    end

    should "keep a hire pending until their recorded start when the provider sends none, then join them on it" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-11-20")

      assert_equal 0, @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-05", employment_status: "employed")
      @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-21", employment_status: "employed")
      assert_equal [ OrgGraph::Events::PersonJoined, "2026-11-20" ], [ stream_events.last.class, stream_events.last.data[:effective_on] ]
    end

    should "refuse half a pair on the first sync as on every later one" do
      assert_raises(ArgumentError) do
        @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", site: "Sydney")
      end
      assert_empty stream_events
    end
  end

  context "#forget_person" do
    should "write the erasure for the system only, and refuse a sync that follows it" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", left_on: "2026-10-01")
      admin = create(:tenant_user, tenant: @tenant, role: :admin)
      as_admin = OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil))

      assert_raises(OrgGraph::Authorization::Refused) do
        as_admin.forget_person(@person_id, effective_on: "2033-11-01", reason: "retention")
      end
      @handler.forget_person(@person_id, effective_on: "2033-11-01", reason: "retention", retention_years: 7)

      assert_instance_of OrgGraph::Events::PersonForgotten, stream_events.last
      assert_raises(RuntimeError, match: /forgotten/) do
        @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left", left_on: "2026-09-01")
      end
    end
  end

  context "#sync_person, holding a leaving to the latest return" do
    setup do
      @handler.record_person(@person_id, provider: "hibob", effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
      sync("2026-04-30", "left", left_on: "2026-04-30")
      sync("2026-09-01", "employed")
    end

    should "answer with the sync's own day for a leaving HiBob dates before the return, the day before it included" do
      assert_equal Date.new(2026, 11, 1), held("2026-11-01", "left", left_on: "2026-08-15")
      assert_equal Date.new(2026, 11, 1), held("2026-11-08", "left", left_on: "2026-08-31")
    end

    should "answer with the leaving it keeps when HiBob corrects it to before the return, and nothing once they agree" do
      assert_nil held("2026-11-01", "left", left_on: "2026-10-31")
      assert_equal Date.new(2026, 10, 31), held("2026-11-05", "left", left_on: "2026-08-15")
      assert_nil held("2026-11-06", "left", left_on: "2026-10-20")
      assert_equal Date.new(2026, 10, 20), OrgGraph::Repository.new.load_person(@person_id).left_on
    end

    should "answer nothing for someone employed, a leaving with no date, or one still to come" do
      assert_nil held("2026-11-01", "employed")
      assert_nil held("2026-11-01", "left", left_on: "2026-12-15")
      assert_nil held("2026-11-02", "left")
    end

    should "take a correction to before the leaving a withdrawn return had followed when that leaving ended no membership" do
      @handler.leave(@person_id, provider: "hibob", effective_on: "2026-08-31")

      assert_nil held("2026-11-05", "left", left_on: "2026-04-15")
      assert_equal Date.new(2026, 4, 15), OrgGraph::Repository.new.load_person(@person_id).left_on
    end
  end

  context "#sync_person, holding a return dated before the leaving" do
    should "write the return of someone the stream holds as left with no leaving date" do
      @handler.record_person(@person_id, provider: "hibob", effective_on: "2026-01-01", employment_status: "left")
      held_return = :not_yielded

      sync("2026-11-01", "employed") { |_, return_held| held_return = return_held }

      assert_nil held_return
      assert_not OrgGraph::Repository.new.load_person(@person_id).left?
    end
  end

  context "#sync_person, holding a leaving after a return to a later start" do
    setup do
      @handler.record_person(@person_id, provider: "hibob", effective_on: "2025-06-01", employment_status: "employed", started_on: "2025-06-01")
      sync("2026-04-30", "left", left_on: "2026-04-30")
      sync("2026-09-01", "employed")
    end

    should "keep a leaving after the start the stream holds when a settled return holds off the provider's later start" do
      OrgGraph::Repository.new.with_person(@person_id) { it.return_to_work(provider: "espalia", effective_on: "2026-09-10") }
      sync("2026-10-16", "employed", started_on: "2026-10-15")
      assert_equal Date.new(2025, 6, 1), OrgGraph::Repository.new.load_person(@person_id).recorded_start

      assert_nil held("2026-11-01", "left", started_on: "2026-10-15", left_on: "2026-10-05")
      assert_equal Date.new(2026, 10, 5), OrgGraph::Repository.new.load_person(@person_id).left_on
    end

    should "report nothing for a leaving before the start an older stream holds, dated on the provider's day, which the next sync keeps" do
      OrgGraph::Repository.new.with_person(@person_id) do |person|
        person.apply(OrgGraph::Events::StartDateChanged.new(data: { person_id: @person_id, provider: "hibob", effective_on: "2026-09-20",
                                                                    started_on: "2026-09-20" }))
      end

      assert_nil held("2026-09-15", "left", left_on: "2026-09-10")
      assert_equal Date.new(2026, 9, 10), OrgGraph::Repository.new.load_person(@person_id).left_on
      assert_equal 0, sync("2026-09-16", "left", left_on: "2026-09-10")
    end
  end

  context "#sync_person, dating nothing after the sync" do
    should "first record a leaver the provider dates later as leaving on the sync's date, recording the later date as upcoming" do
      sync("2026-11-01", "left", started_on: "2025-06-01", left_on: "2026-11-20")

      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-11-20" ] ],
                   stream_events.map { [ it.class, it.data[:left_on] ] }
    end

    should "keep the start of someone employed when the provider moves it past the sync's date, and write it once it arrives" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")

      assert_equal 0, sync("2026-11-01", "pending", started_on: "2026-12-01")
      assert_equal 0, sync("2026-11-02", "pending", started_on: "2026-12-01")
      assert_equal 1, sync("2026-12-01", "employed", started_on: "2026-12-01")
      assert_equal 0, sync("2026-12-02", "employed", started_on: "2026-12-01")
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::StartDateChanged, "2026-12-01" ] ], dated_events
    end

    should "move a pending hire's start to a later date the provider holds, and join them on it" do
      sync("2026-11-01", "pending", started_on: "2026-12-01")

      assert_equal 1, sync("2026-11-01", "pending", started_on: "2026-12-05")
      assert_equal 0, sync("2026-11-02", "pending", started_on: "2026-12-05")
      assert_equal 1, sync("2026-12-05", "employed", started_on: "2026-12-05")
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::StartDateChanged, "2026-12-05" ],
                     [ OrgGraph::Events::PersonJoined, "2026-12-05" ] ], dated_events
    end

    should "join a hire reported employed with a start ahead on the sync's date, and write the start once it arrives" do
      sync("2026-11-01", "pending", started_on: "2026-12-01")

      assert_equal [ 1, 0 ], [ sync("2026-11-01", "employed", started_on: "2026-12-05"), sync("2026-11-02", "employed", started_on: "2026-12-05") ]
      assert_equal [ 1, 0 ], [ sync("2026-12-05", "employed", started_on: "2026-12-05"), sync("2026-12-06", "employed", started_on: "2026-12-05") ]
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonJoined, "2026-11-01" ],
                     [ OrgGraph::Events::StartDateChanged, "2026-12-05" ] ], dated_events
    end

    should "check a termination date against the start the stream keeps when the provider's start is ahead" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")

      assert_equal [ 1, 0 ], [ sync("2026-11-20", "left", started_on: "2026-12-01", left_on: "2026-11-15"),
                               sync("2026-11-21", "left", started_on: "2026-12-01", left_on: "2026-11-15") ]
      assert_equal [ OrgGraph::Events::PersonLeft, "2026-11-15" ], dated_events.last
    end

    should "end a hire first synced as left before their start where one first synced pending ends" do
      recorded = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-2").id
      hire = { provider: "hibob", started_on: "2027-01-10" }
      @handler.sync_person(recorded, **hire, effective_on: "2026-12-17", employment_status: "pending")
      [ "2026-12-18", "2027-01-10", "2027-01-20" ].each do |on|
        @handler.sync_person(recorded, **hire, effective_on: on, employment_status: "left", left_on: "2027-01-10")
        sync(on, "left", started_on: "2027-01-10", left_on: "2027-01-10")
        assert_equal leaving_state(recorded), leaving_state(@person_id), on
      end

      assert_equal [ true, "2027-01-10", "2027-01-10", true ], leaving_state(@person_id).first(4)
    end

    should "keep a pending hire's leaving on the sync's date when later syncs hold a termination date before their start" do
      sync("2026-11-01", "pending", started_on: "2027-01-10")

      assert_equal [ 1, 0 ], [ sync("2026-12-05", "left", started_on: "2027-01-10", left_on: "2026-12-01"),
                               sync("2026-12-06", "left", started_on: "2027-01-10", left_on: "2026-12-01") ]
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-12-05" ] ], dated_events
    end

    should "write no leaving or return before its date across four syncs that call a rehire off" do
      sync("2026-01-15", "employed", started_on: "2025-06-01")

      [ [ "2026-03-01", "left", { left_on: "2026-03-31" }, 2 ],
        [ "2026-03-02", "pending", { started_on: "2026-05-01" }, 0 ],
        [ "2026-03-05", "left", { left_on: "2026-05-20" }, 1 ],
        [ "2026-03-10", "employed", {}, 1 ] ].each do |on, status, dates, written|
        assert_equal [ written, 0 ], [ sync(on, status, **dates), sync(on, status, **dates) ], on
      end

      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-01-15" ], [ OrgGraph::Events::PersonLeft, "2026-03-01" ],
                     [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-03-01" ], [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-03-05" ],
                     [ OrgGraph::Events::PersonReturned, "2026-03-10" ] ], dated_events
    end

    should "date no return before the leaving it follows, and keep History and the person on the same dates" do
      sync("2026-01-15", "employed", started_on: "2025-06-01")

      sync("2026-03-01", "left", left_on: "2026-03-31")
      sync("2026-03-02", "employed", started_on: "2026-05-01")
      sync("2026-03-05", "left", left_on: "2026-05-20")
      sync("2026-03-10", "employed")

      left_on = stream_events.grep(OrgGraph::Events::PersonLeft).map { it.data[:effective_on] }.min
      assert stream_events.grep(OrgGraph::Events::PersonReturned).all? { it.data[:effective_on] > left_on }
      person = OrgGraph::Repository.new.load_person(@person_id)
      periods = OrgGraph::Projections::History.employment_status(stream_events).chunk_while { |a, b| a.last == b.last }.map(&:first)
      assert_equal [ [ person.recorded_start, "employed" ], [ person.left_on + 1, "left" ], [ person.returned_on, "employed" ] ], periods
    end

    should "return someone on the sync's date when the provider calls off a leaving before a start it moved ahead" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      sync("2026-11-01", "pending", started_on: "2026-12-01")

      assert_equal [ 2, 0 ], [ sync("2026-11-01", "left", left_on: "2026-11-15"), sync("2026-11-02", "left", left_on: "2026-11-15") ]
      assert_equal [ 1, 0 ], [ sync("2026-11-05", "employed"), sync("2026-11-06", "employed") ]
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-11-01" ],
                     [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonReturned, "2026-11-05" ] ], dated_events
    end

    should "return a leaver reported employed with a start ahead on the sync's date, and write the start once it arrives" do
      sync("2026-06-01", "employed", started_on: "2023-01-15")
      sync("2026-06-30", "left", left_on: "2026-06-30")

      assert_equal [ 1, 0 ], [ sync("2026-11-01", "employed", started_on: "2026-12-01"), sync("2026-11-02", "employed", started_on: "2026-12-01") ]
      assert_equal [ OrgGraph::Events::PersonReturned, "2026-11-01" ], dated_events.last
      assert_equal [ [ Date.new(2023, 1, 15), "employed" ], [ Date.new(2026, 7, 1), "left" ], [ Date.new(2026, 11, 1), "employed" ] ],
        OrgGraph::Projections::History.employment_status(stream_events)

      assert_equal [ 1, 0 ], [ sync("2026-12-01", "employed", started_on: "2026-12-01"), sync("2026-12-02", "employed", started_on: "2026-12-01") ]
      assert_equal [ OrgGraph::Events::StartDateChanged, "2026-12-01" ], dated_events.last
      assert_equal [ [ Date.new(2023, 1, 15), "employed" ], [ Date.new(2026, 7, 1), "left" ], [ Date.new(2026, 12, 1), "employed" ] ],
        OrgGraph::Projections::History.employment_status(stream_events)
    end

    should "leave someone employed on the sync's date when their stream already holds a start after it, and hold the later date" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      OrgGraph::Repository.new.with_person(@person_id) { it.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20") }

      assert_equal [ 2, 0 ], [ sync("2026-11-01", "left", left_on: "2026-11-10"), sync("2026-11-02", "left", left_on: "2026-11-10") ]
      assert_equal [ [ OrgGraph::Events::PersonLeft, "2026-11-01" ], [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-11-01" ] ], dated_events.last(2)
      assert_equal({ left_on: Date.new(2026, 11, 10), provider: "hibob", upcoming_since: Date.new(2026, 11, 1) },
        OrgGraph::Repository.new.load_person(@person_id).upcoming_leaving)
    end

    should "leave someone on the provider's date before a start still ahead, the same on a repeat sync of the row" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      OrgGraph::Repository.new.with_person(@person_id) { it.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20") }

      assert_equal [ 1, 0 ], [ sync("2026-11-05", "left", started_on: "2026-11-20", left_on: "2026-11-03"),
                               sync("2026-11-06", "left", started_on: "2026-11-20", left_on: "2026-11-03") ]
      assert_equal [ [ OrgGraph::Events::PersonLeft, "2026-11-03" ] ], dated_events.select { it.first == OrgGraph::Events::PersonLeft }
      assert_equal Date.new(2026, 11, 3), OrgGraph::Repository.new.load_person(@person_id).left_on
    end

    should "leave someone on the provider's date when History holds no start before it, the same on a repeat sync of the row" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      OrgGraph::Repository.new.with_person(@person_id) { it.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20") }

      assert_equal [ 1, 0 ], [ sync("2026-11-05", "left", started_on: "2026-11-20", left_on: "2025-05-01"),
                               sync("2026-11-06", "left", started_on: "2026-11-20", left_on: "2025-05-01") ]
      assert_equal [ [ OrgGraph::Events::PersonLeft, "2025-05-01" ] ], dated_events.select { it.first == OrgGraph::Events::PersonLeft }
    end

    should "leave someone on the sync's day for a date before a start already past, the same on a repeat sync of the row" do
      sync("2026-11-01", "employed", started_on: "2026-10-20")

      assert_equal [ 1, 0 ], [ sync("2026-11-05", "left", started_on: "2026-10-20", left_on: "2026-10-03"),
                               sync("2026-11-06", "left", started_on: "2026-10-20", left_on: "2026-10-03") ]
      assert_equal [ OrgGraph::Events::PersonLeft, "2026-11-05" ], dated_events.last
    end

    should "write a later date before a start still ahead on its day, after the provider stops returning the person" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      OrgGraph::Repository.new.with_person(@person_id) { it.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20") }
      sync("2026-11-01", "left", left_on: "2026-11-10")

      assert_equal 0, @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-02")
      assert_equal :applied, @handler.apply_upcoming_leaving(@person_id, today: Date.new(2026, 11, 10))

      person = OrgGraph::Repository.new.load_person(@person_id)
      assert_equal [ Date.new(2026, 11, 10), Date.new(2026, 11, 20), nil ], [ person.left_on, person.recorded_start, person.upcoming_leaving ]
      assert_equal [ OrgGraph::Events::PersonLeft, "2026-11-10" ], dated_events.last
    end

    should "drop a later date before a start still ahead when a later sync reports the person employed with no leaving date" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      OrgGraph::Repository.new.with_person(@person_id) { it.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20") }
      sync("2026-11-01", "left", left_on: "2026-11-10")

      sync("2026-11-03", "employed")

      assert_equal [ OrgGraph::Events::PersonReturned, "2026-11-03" ], dated_events.last
      assert_nil OrgGraph::Repository.new.load_person(@person_id).upcoming_leaving
      assert_nil @handler.apply_upcoming_leaving(@person_id, today: Date.new(2026, 11, 10))
    end

    should "drop an upcoming date when a later sync sends a date before the start that it rules out" do
      sync("2026-03-01", "employed", started_on: "2025-06-01")
      sync("2026-03-01", "left", left_on: "2026-02-28")
      sync("2026-03-05", "left", left_on: "2026-03-31")

      assert_equal 1, sync("2026-03-06", "left", left_on: "2025-01-01")
      assert_equal [ OrgGraph::Events::UpcomingLeavingDateDropped, "2026-03-06" ], dated_events.last
      assert_equal "superseded", stream_events.last.data[:reason]
      assert_nil @handler.apply_upcoming_leaving(@person_id, today: Date.new(2026, 3, 31))
      assert_equal Date.new(2026, 2, 28), OrgGraph::Repository.new.load_person(@person_id).left_on
    end

    should "hold no later date before the start of a hire who never started, the same on a repeat sync" do
      sync("2026-11-01", "pending", started_on: "2027-01-10")

      assert_equal [ 1, 0 ], [ sync("2026-12-05", "left", started_on: "2027-01-10", left_on: "2026-12-20"),
                               sync("2026-12-06", "left", started_on: "2027-01-10", left_on: "2026-12-20") ]
      assert_equal [ OrgGraph::Events::PersonLeft, "2026-12-05" ], dated_events.last
      assert_nil OrgGraph::Repository.new.load_person(@person_id).upcoming_leaving
    end

    should "keep an upcoming date when a later sync sends no leaving date" do
      sync("2026-03-01", "employed", started_on: "2025-06-01")
      sync("2026-03-01", "left", left_on: "2026-02-28")
      sync("2026-03-05", "left", left_on: "2026-03-31")

      assert_equal 0, sync("2026-03-06", "left")
      assert_equal Date.new(2026, 3, 31), OrgGraph::Repository.new.load_person(@person_id).upcoming_leaving[:left_on]
    end


    should "correct a leaving made before a start the stream holds to the provider's date once it arrives" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      OrgGraph::Repository.new.with_person(@person_id) { it.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20") }
      sync("2026-11-01", "left", started_on: "2026-11-20", left_on: "2026-11-10")

      assert_equal [ 1, 0 ], [ sync("2026-11-10", "left", started_on: "2026-11-20", left_on: "2026-11-10"),
                               sync("2026-11-11", "left", started_on: "2026-11-20", left_on: "2026-11-10") ]
      assert_equal [ [ OrgGraph::Events::PersonLeft, "2026-11-01" ], [ OrgGraph::Events::UpcomingLeavingDateRecorded, "2026-11-01" ],
                     [ OrgGraph::Events::PersonLeft, "2026-11-10" ] ], dated_events.last(3)
    end

    should "leave someone employed on the sync's date when the provider stops returning them and their stream holds a start after it" do
      sync("2026-11-01", "employed", started_on: "2025-06-01")
      OrgGraph::Repository.new.with_person(@person_id) { it.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20") }

      assert_equal [ 1, 0 ], [ 1, 2 ].map { @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-0#{it}") }
      assert_equal [ OrgGraph::Events::PersonLeft, "2026-11-01" ], dated_events.last
    end
  end

  context "#record_absence" do
    should "leave someone the provider stopped returning, once" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed")

      first = @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-02")
      again = @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-03")

      assert_equal [ 1, 0 ], [ first, again ]
      assert_instance_of OrgGraph::Events::PersonLeft, stream_events.last
      assert_equal "2026-11-02", stream_events.last.data[:effective_on]
    end

    should "write its leaving under the handler's cause, as every other command does" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed")
      cause_id = SecureRandom.uuid_v7

      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM, cause_id:)
                              .record_absence(@person_id, provider: "hibob", effective_on: "2026-11-02")

      assert_equal cause_id, stream_events.last.metadata[:correlation_id]
    end

    should "leave a future starter who disappears before their start date" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-12-01")

      assert_equal 1, @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-02")
      assert_instance_of OrgGraph::Events::PersonLeft, stream_events.last
    end

    should "write nothing for someone the provider already reported as left" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed")
      @handler.sync_person(@person_id, provider: "hibob", effective_on: "2026-11-02", employment_status: "left")

      assert_equal 0, @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-05")
      assert_equal "2026-11-02", stream_events.last.data[:effective_on]
    end

    should "leave someone employed on the sync's date when the provider moved their start past it" do
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2026-10-01")
      @handler.sync_person(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-12-01")

      assert_equal 1, @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-02")
      assert_equal [ [ OrgGraph::Events::PersonRecorded, "2026-11-01" ], [ OrgGraph::Events::PersonLeft, "2026-11-02" ] ],
        stream_events.map { |e| [ e.class, e.data[:effective_on] ] }
    end

    should "write nothing for someone the Org Graph never recorded" do
      assert_equal 0, @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-02")
      assert_empty stream_events
    end
  end

  context "#apply_facts" do
    should "leave a person the Org Graph has not recorded alone" do
      assert_equal 0, @handler.apply_facts(@person_id, **PROVENANCE, title: "Engineer")
      assert_empty stream_events
    end

    should "write one event per differing fact in a single load, and none for the rest" do
      manager_id = SecureRandom.uuid_v7
      @handler.record_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer",
        level: "5", manager_id: manager_id, site: "Sydney", country: "Australia")

      written = @handler.apply_facts(@person_id, **PROVENANCE, title: "Senior Engineer", level: "5",
        manager_id: nil, site: "Sydney", country: "Australia")

      assert_equal 2, written
      assert_equal [ OrgGraph::Events::TitleChanged, OrgGraph::Events::ManagerChanged ], stream_events.drop(1).map(&:class)
    end

    should "not compare a fact it was not given" do
      @handler.record_person(@person_id, **PROVENANCE, employment_status: "employed", cost_centre: "CC-100")

      assert_equal 0, @handler.apply_facts(@person_id, **PROVENANCE, title: nil)
    end

    should "refuse a fact it does not name, or half a pair, recorded or not" do
      assert_raises(ArgumentError) { @handler.apply_facts(@person_id, **PROVENANCE, department: "Design") }

      @handler.record_person(@person_id, **PROVENANCE, employment_status: "employed")

      assert_raises(ArgumentError) { @handler.apply_facts(@person_id, **PROVENANCE, department: "Design") }
      assert_raises(ArgumentError) { @handler.apply_facts(@person_id, **PROVENANCE, site: "Sydney") }
    end
  end

  context "memberships" do
    setup do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      level = SecureRandom.uuid_v7
      @squad = SecureRandom.uuid_v7
      @retired = SecureRandom.uuid_v7
      structure.define_taxonomy([ { level_id: level, name: "Squad" } ], effective_on: "2026-01-01")
      structure.create_unit(@squad, "Payments", level_id: level, effective_on: "2026-01-01")
      structure.create_unit(@retired, "Billing", level_id: level, effective_on: "2026-01-01")
      @handler.record_person(@person_id, **PROVENANCE, employment_status: "employed")
    end

    should "set and end a membership in the person's stream" do
      @handler.set_membership(@person_id, @squad, allocation: 0.5, role: "Engineer", **HELD_BY_ESPALIA)
      @handler.end_membership(@person_id, @squad, **HELD_BY_ESPALIA)

      assert_equal [ OrgGraph::Events::MembershipSet, OrgGraph::Events::MembershipEnded ], stream_events.drop(1).map(&:class)
    end

    should "move a membership to another unit as one event, keeping its terms" do
      @handler.set_membership(@person_id, @squad, allocation: 0.5, role: "Engineer", **HELD_BY_ESPALIA)
      @handler.move_membership(@person_id, @squad, @retired, effective_on: "2026-12-01", moved_by_id: @person_id)
      moved = stream_events.last

      assert_kind_of OrgGraph::Events::MembershipMoved, moved
      assert_equal [ @squad, @retired, 0.5, "Engineer", "espalia", "2026-12-01" ],
                   moved.data.values_at(:from_unit_id, :unit_id, :allocation, :role, :provider, :effective_on)
      assert_raises(RuntimeError, match: /Not a member/) { @handler.end_membership(@person_id, @squad, **HELD_BY_ESPALIA) }
    end

    should "end the old membership instead when the person is already in the destination" do
      @handler.set_membership(@person_id, @squad, **HELD_BY_ESPALIA)
      @handler.set_membership(@person_id, @retired, allocation: 0.3, **HELD_BY_ESPALIA)
      @handler.move_membership(@person_id, @squad, @retired, effective_on: "2026-12-01")

      assert_kind_of OrgGraph::Events::MembershipEnded, stream_events.last
      assert_equal @squad, stream_events.last.data[:unit_id]
    end

    should "refuse a move to a missing unit, the same unit, or before the membership began" do
      @handler.set_membership(@person_id, @squad, **HELD_BY_ESPALIA)

      assert_raises(RuntimeError, match: /Unit not found/) do
        @handler.move_membership(@person_id, @squad, SecureRandom.uuid_v7, effective_on: "2026-12-01")
      end
      assert_raises(RuntimeError, match: /unit it is in/) do
        @handler.move_membership(@person_id, @squad, @squad, effective_on: "2026-12-01")
      end
      assert_raises(RuntimeError, match: /before it begins/) do
        @handler.move_membership(@person_id, @squad, @retired, effective_on: "2026-10-01")
      end
    end

    should "refuse a unit that does not exist or is retired" do
      @handler.set_membership(@person_id, @retired, **HELD_BY_ESPALIA)
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).retire_unit(@retired, effective_on: "2026-06-30")

      assert_raises(RuntimeError, match: /Unit not found/) { @handler.set_membership(@person_id, SecureRandom.uuid_v7, **HELD_BY_ESPALIA) }
      assert_raises(RuntimeError, match: /Unit not found/) { @handler.set_membership(@person_id, "squad", **HELD_BY_ESPALIA) }
      assert_raises(RuntimeError, match: /retired/) { @handler.set_membership(@person_id, @retired, allocation: 0.5, **HELD_BY_ESPALIA) }
      assert_kind_of OrgGraph::Events::MembershipEnded, stream_events.last
    end

    should "not see another tenant's unit" do
      ActsAsTenant.with_tenant(create(:tenant)) do
        assert_raises(RuntimeError, match: /Unit not found/) { @handler.set_membership(@person_id, @squad, **HELD_BY_ESPALIA) }
      end
    end
  end

  context "refusing another provider's facts" do
    setup do
      @structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      @handler.record_person(@person_id, **PROVENANCE, employment_status: "employed", title: "Engineer")
    end

    should "refuse a fact from a provider that doesn't hold it, naming the one that does" do
      assert_raises(RuntimeError, match: "HiBob supplies title; change it there") do
        @handler.change_title(@person_id, "Designer", **HELD_BY_ESPALIA)
      end
      assert_raises(RuntimeError, match: "HiBob supplies site") do
        @handler.apply_facts(@person_id, **HELD_BY_ESPALIA, site: "Sydney", country: "Australia")
      end
    end

    should "take a fact from whoever holds it once the setting changes" do
      @structure.set_fact_provider("title", "espalia", effective_on: "2026-11-01")

      @handler.change_title(@person_id, "Designer", **HELD_BY_ESPALIA)
      assert_equal "Designer", stream_events.last.data[:title]
      assert_raises(RuntimeError, match: "Espalia supplies title") { @handler.change_title(@person_id, "Lead", **PROVENANCE) }
    end

    should "refuse a sync whose status another provider holds, before touching the stream" do
      @structure.set_fact_provider("employment_status", "espalia", effective_on: "2026-11-01")
      written = stream_events.size

      assert_raises(RuntimeError, match: "Espalia supplies employment_status") do
        @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left")
      end
      assert_raises(RuntimeError, match: "Espalia supplies employment_status") { @handler.leave(@person_id, **PROVENANCE) }
      assert_equal written, stream_events.size
    end

    should "refuse an absence whose status another provider holds, but not one that writes nothing" do
      @structure.set_fact_provider("employment_status", "espalia", effective_on: "2026-11-01")
      written = stream_events.size

      assert_raises(RuntimeError, match: "Espalia supplies employment_status") do
        @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-02")
      end
      assert_equal written, stream_events.size

      @handler.leave(@person_id, **HELD_BY_ESPALIA)
      assert_equal 0, @handler.record_absence(@person_id, provider: "hibob", effective_on: "2026-11-03")
    end

    should "let Espalia record and edit a person who carries no external id from the fact's provider" do
      [ create(:person, tenant: @tenant), create(:person, tenant: @tenant, hris_source: "bamboohr", external_id: "b-1") ].each do |person|
        @handler.record_person(person.id, **HELD_BY_ESPALIA, employment_status: "employed", title: "Engineer")
        @handler.change_title(person.id, "Designer", **HELD_BY_ESPALIA)

        assert_equal "Designer", Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).to_a.last.data[:title]
      end
    end

    should "refuse the HRIS sync for a person who carries no external id from it" do
      hand_added = create(:person, tenant: @tenant)
      @handler.record_person(hand_added.id, **HELD_BY_ESPALIA, employment_status: "employed")

      assert_raises(RuntimeError, match: "Espalia supplies employment_status;") do
        @handler.sync_person(hand_added.id, **PROVENANCE, employment_status: "employed", title: "Engineer")
      end
      assert_raises(RuntimeError, match: "Espalia supplies title;") { @handler.change_title(hand_added.id, "Engineer", **PROVENANCE) }
    end

    context "while a Structure rebuild has emptied the fact providers" do
      setup do
        @structure.set_fact_provider("employment_status", "espalia", effective_on: "2026-11-01")
        OrgGraph::Projections::Structure.reset!(tenant: @tenant)
      end

      should "still refuse a fact from a provider that doesn't hold it, writing nothing" do
        written = stream_events.size

        assert_raises(RuntimeError, match: "HiBob supplies title; change it there") do
          @handler.change_title(@person_id, "Designer", **HELD_BY_ESPALIA)
        end
        assert_raises(RuntimeError, match: "HiBob supplies site") do
          @handler.apply_facts(@person_id, **HELD_BY_ESPALIA, site: "Sydney", country: "Australia")
        end
        assert_raises(RuntimeError, match: "Espalia supplies employment_status") do
          @handler.sync_person(@person_id, **PROVENANCE, employment_status: "left")
        end
        assert_equal written, stream_events.size
      end

      should "still take each fact from whoever holds it" do
        @handler.change_title(@person_id, "Designer", **PROVENANCE)
        @handler.leave(@person_id, **HELD_BY_ESPALIA)

        assert_equal %w[TitleChanged PersonLeft], stream_events.last(2).map { it.event_type.demodulize }
      end
    end

    should "take a membership only from its unit's provider" do
      level = SecureRandom.uuid_v7
      team = SecureRandom.uuid_v7
      @structure.define_taxonomy([ { level_id: level, name: "Team" } ], effective_on: "2026-01-01")
      @structure.set_level_provider(level, "hibob", effective_on: "2026-01-01")
      @structure.create_unit(team, "Payments", level_id: level, effective_on: "2026-01-01", provider: "hibob", external_ref: "t-1")

      assert_raises(OrgGraph::ProviderRefused, match: "HiBob supplies this unit; change its members there") do
        @handler.set_membership(@person_id, team, **HELD_BY_ESPALIA)
      end
      @handler.set_membership(@person_id, team, **PROVENANCE)
      assert_raises(OrgGraph::ProviderRefused, match: "HiBob supplies this unit; change its members there") do
        @handler.end_membership(@person_id, team, **HELD_BY_ESPALIA)
      end
      assert_nothing_raised { @handler.end_membership(@person_id, team, **PROVENANCE) }
    end

    context "for a person the unit's provider does not know" do
      setup do
        level = SecureRandom.uuid_v7
        @team = SecureRandom.uuid_v7
        @structure.define_taxonomy([ { level_id: level, name: "Team" } ], effective_on: "2026-01-01")
        @structure.set_level_provider(level, "hibob", effective_on: "2026-01-01")
        @structure.create_unit(@team, "Payments", level_id: level, effective_on: "2026-01-01", provider: "hibob", external_ref: "t-1")
        @hand_added = create(:person, tenant: @tenant).id
        @handler.record_person(@hand_added, **HELD_BY_ESPALIA, employment_status: "employed")
      end

      should "let Espalia place them in a unit the HRIS supplies, and end it" do
        @handler.set_membership(@hand_added, @team, **HELD_BY_ESPALIA)
        assert_equal "espalia", OrgMembership.find_by!(person_id: @hand_added, unit_id: @team).provider

        @handler.end_membership(@hand_added, @team, **HELD_BY_ESPALIA)
        assert_nil OrgMembership.find_by(person_id: @hand_added, unit_id: @team)
      end

      should "let Espalia move them into it and confirm the membership" do
        squads = SecureRandom.uuid_v7
        squad = SecureRandom.uuid_v7
        @structure.define_taxonomy([ { level_id: OrgTaxonomyLevel.first.id, name: "Team" }, { level_id: squads, name: "Squad" } ],
                                   effective_on: "2026-01-01")
        @structure.create_unit(squad, "Billing", level_id: squads, effective_on: "2026-01-01")
        @handler.set_membership(@hand_added, squad, **HELD_BY_ESPALIA)

        @handler.move_membership(@hand_added, squad, @team, effective_on: "2026-11-02")
        assert_nothing_raised { @handler.confirm_fact(@hand_added, "membership", unit_id: @team, effective_on: "2026-11-03", confirmed_by_id: @person_id) }
      end

      should "let Espalia end, move and confirm its membership once the HRIS knows them" do
        other_team = SecureRandom.uuid_v7
        @structure.create_unit(other_team, "Search", level_id: OrgTaxonomyLevel.first.id, effective_on: "2026-01-01",
                                                     provider: "hibob", external_ref: "t-2")
        @handler.set_membership(@hand_added, @team, **HELD_BY_ESPALIA)
        Person.find(@hand_added).update!(hris_source: "hibob", external_id: "hb-2")

        @handler.move_membership(@hand_added, @team, other_team, effective_on: "2026-11-02")
        @handler.confirm_fact(@hand_added, "membership", unit_id: other_team, effective_on: "2026-11-03", confirmed_by_id: @person_id)
        @handler.end_membership(@hand_added, other_team, **HELD_BY_ESPALIA, effective_on: "2026-11-04")
        assert_not OrgMembership.exists?(person_id: @hand_added)
      end

      should "still refuse a person the HRIS knows" do
        Person.find(@hand_added).update!(hris_source: "hibob", external_id: "hb-2")

        assert_raises(OrgGraph::ProviderRefused, match: "HiBob supplies this unit; change its members there") do
          @handler.set_membership(@hand_added, @team, **HELD_BY_ESPALIA)
        end
      end
    end

    should "move a membership only into a unit the membership's provider supplies" do
      squads, teams = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      squad, team = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      @structure.define_taxonomy([ { level_id: teams, name: "Team" }, { level_id: squads, name: "Squad" } ], effective_on: "2026-01-01")
      @structure.set_level_provider(teams, "hibob", effective_on: "2026-01-01")
      @structure.create_unit(squad, "Payments", level_id: squads, effective_on: "2026-01-01")
      @structure.create_unit(team, "Billing", level_id: teams, effective_on: "2026-01-01", provider: "hibob", external_ref: "t-1")
      @handler.set_membership(@person_id, squad, **HELD_BY_ESPALIA)

      assert_raises(OrgGraph::ProviderRefused, match: "HiBob supplies this unit; change its members there") do
        @handler.move_membership(@person_id, squad, team, effective_on: "2026-12-01")
      end
    end

    context "while a Members rebuild has emptied the member list" do
      setup do
        teams, squads = SecureRandom.uuid_v7, SecureRandom.uuid_v7
        @team, @other_team, @squad = SecureRandom.uuid_v7, SecureRandom.uuid_v7, SecureRandom.uuid_v7
        @structure.define_taxonomy([ { level_id: teams, name: "Team" }, { level_id: squads, name: "Squad" } ], effective_on: "2026-01-01")
        @structure.set_level_provider(teams, "hibob", effective_on: "2026-01-01")
        @structure.create_unit(@team, "Payments", level_id: teams, effective_on: "2026-01-01", provider: "hibob", external_ref: "t-1")
        @structure.create_unit(@other_team, "Search", level_id: teams, effective_on: "2026-01-01", provider: "hibob", external_ref: "t-2")
        @structure.create_unit(@squad, "Billing", level_id: squads, effective_on: "2026-01-01")
      end

      should "still refuse to move an Espalia membership into a unit the HRIS supplies" do
        @handler.set_membership(@person_id, @squad, **HELD_BY_ESPALIA)
        empty_member_list

        assert_raises(OrgGraph::ProviderRefused, match: "HiBob supplies this unit; change its members there") do
          @handler.move_membership(@person_id, @squad, @team, effective_on: "2026-12-01")
        end
      end

      should "still refuse to move an HRIS membership into a unit Espalia supplies" do
        @handler.set_membership(@person_id, @team, **PROVENANCE)
        empty_member_list

        assert_raises(RuntimeError, match: "Espalia supplies this unit;") do
          @handler.move_membership(@person_id, @team, @squad, effective_on: "2026-12-01")
        end
      end

      should "refuse to end a membership when a Structure rebuild has emptied the units too" do
        @handler.set_membership(@person_id, @squad, **HELD_BY_ESPALIA)
        empty_member_list
        OrgUnit.where(id: @squad).delete_all
        written = stream_events.size

        assert_raises(RuntimeError, match: "Unit not found") do
          @handler.end_membership(@person_id, @squad, **HELD_BY_ESPALIA)
        end
        assert_equal written, stream_events.size
      end

      should "let Espalia end, move and confirm the membership it holds for someone the HRIS now knows" do
        hand_added = create(:person, tenant: @tenant).id
        @handler.record_person(hand_added, **HELD_BY_ESPALIA, employment_status: "employed")
        @handler.set_membership(hand_added, @team, **HELD_BY_ESPALIA)
        Person.find(hand_added).update!(hris_source: "hibob", external_id: "hb-2")
        empty_member_list

        @handler.set_membership(hand_added, @team, **HELD_BY_ESPALIA, role: "Lead")
        @handler.move_membership(hand_added, @team, @other_team, effective_on: "2026-11-02")
        @handler.confirm_fact(hand_added, "membership", unit_id: @other_team, effective_on: "2026-11-03", confirmed_by_id: @person_id)
        @handler.end_membership(hand_added, @other_team, **HELD_BY_ESPALIA, effective_on: "2026-11-04")

        assert_equal %w[MembershipSet MembershipSet MembershipMoved FactConfirmed MembershipEnded],
                     Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(hand_added))
                          .to_a.map { it.class.name.demodulize }.grep(/Membership|FactConfirmed/)
      end
    end
  end
end
