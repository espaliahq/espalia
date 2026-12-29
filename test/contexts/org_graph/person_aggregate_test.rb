# frozen_string_literal: true

require "test_helper"

class OrgGraph::PersonAggregateTest < ActiveSupport::TestCase
  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze
  TODAY = { provider: "hibob", today: "2026-11-01" }.freeze

  setup do
    @aggregate = OrgGraph::PersonAggregate.new
    @person_id = SecureRandom.uuid_v7
    @manager_id = SecureRandom.uuid_v7
  end

  def record(employment_status: "employed", **facts)
    @aggregate.record(@person_id, **PROVENANCE, employment_status: employment_status, **facts)
  end

  def events
    @aggregate.unpublished_events.to_a
  end

  def every_kind_of_event
    record(employment_status: "pending", title: "Engineer", manager_id: @manager_id, fte: 1)
    @aggregate.change_start_date(PROVENANCE[:effective_on], provider: "hibob", today: PROVENANCE[:effective_on])
    @aggregate.join(**PROVENANCE)
    @aggregate.change_title("Senior Engineer", **PROVENANCE)
    @aggregate.change_level("L4", **PROVENANCE)
    @aggregate.change_manager(SecureRandom.uuid_v7, **PROVENANCE)
    @aggregate.change_cost_centre("CC-100 Platform", **PROVENANCE)
    @aggregate.change_site(site: "Melbourne", country: "Australia", **PROVENANCE)
    @aggregate.change_employment(fte: 0.6, employment_type: "Part time", **PROVENANCE)
    @aggregate.leave(**PROVENANCE)
    @aggregate.return_to_work(**PROVENANCE)
    events
  end

  context "every event" do
    should "carry the person, the provider and the effective date" do
      every_kind_of_event.each do |event|
        assert_equal @person_id, event.data[:person_id], event.class.name
        assert_equal "hibob", event.data[:provider], event.class.name
        assert_equal "2026-11-01", event.data[:effective_on], event.class.name
      end
    end

    should "hold only named operational facts, never an identifier" do
      allowed = %i[person_id provider effective_on employment_status started_on left_on left_on_source] + %i[
        title level manager_id cost_centre site country fte employment_type
      ]

      kinds = every_kind_of_event.each { |event| assert_empty event.data.keys - allowed, event.class.name }.map(&:class)
      assert_equal 11, kinds.uniq.size

      leaver = OrgGraph::PersonAggregate.new
      leaver.record(@person_id, **PROVENANCE, employment_status: "left", left_on: "2026-10-31", left_on_source: "row_updated")
      assert_empty leaver.unpublished_events.sole.data.keys - allowed
    end
  end

  context "FACT_KINDS" do
    should "name a provider setting for every fact a command writes" do
      record_keywords = OrgGraph::PersonAggregate.instance_method(:record).parameters.filter_map { |type, name| name if type == :key }
      written = record_keywords - %i[provider effective_on]

      assert_empty written - OrgGraph::PersonAggregate::FACT_KINDS.keys
      assert_empty OrgGraph::PersonAggregate::FACT_KINDS.values - OrgGraph::StructureAggregate::FACTS
    end
  end

  context "#record" do
    should "record the facts as they stood" do
      record(started_on: Date.new(2024, 3, 4), title: " Engineer ", level: "L3", manager_id: @manager_id,
        cost_centre: "CC-100", site: "Sydney", country: "Australia", fte: "0.8", employment_type: "Permanent")

      assert_equal [ OrgGraph::Events::PersonRecorded ], events.map(&:class)
      data = events.first.data
      assert_equal "employed", data[:employment_status]
      assert_equal "2024-03-04", data[:started_on]
      assert_nil data[:left_on]
      assert_equal "Engineer", data[:title]
      assert_equal @manager_id, data[:manager_id]
      assert_in_delta 0.8, data[:fte]
    end

    should "refuse a second record" do
      record
      assert_raises(RuntimeError, match: /already recorded/) { record }
    end

    should "refuse an unknown employment status" do
      assert_raises(RuntimeError, match: /employment status/) { record(employment_status: "contractor") }
    end

    should "refuse an unknown provider" do
      assert_raises(RuntimeError, match: /Unknown provider/) do
        @aggregate.record(@person_id, provider: "workday", effective_on: "2026-11-01", employment_status: "employed")
      end
    end

    should "refuse a missing or malformed effective date" do
      assert_raises(RuntimeError, match: /Effective date/) do
        @aggregate.record(@person_id, provider: "hibob", effective_on: nil, employment_status: "employed")
      end
      assert_raises(RuntimeError, match: /Invalid effective_on/) do
        @aggregate.record(@person_id, provider: "hibob", effective_on: "1 Nov", employment_status: "employed")
      end
    end

    should "store a date-time as its date" do
      [ Time.zone.parse("2026-11-01 23:30"), DateTime.new(2026, 11, 1, 10) ].each do |moment|
        aggregate = OrgGraph::PersonAggregate.new
        aggregate.record(@person_id, provider: "hibob", effective_on: moment, employment_status: "employed")
        assert_equal "2026-11-01", aggregate.unpublished_events.first.data[:effective_on]
      end
    end

    should "refuse a leaving date before the start date" do
      assert_raises(RuntimeError, match: /leave before they start/) do
        record(employment_status: "left", started_on: "2026-01-10", left_on: "2025-12-01")
      end
    end

    should "keep where a worked-out leaving date came from" do
      record(employment_status: "left", left_on: "2025-12-01", left_on_source: "row_updated")

      assert_equal [ "2025-12-01", "row_updated" ], events.sole.data.values_at(:left_on, :left_on_source)
    end

    should "refuse an unknown leaving date source, or one with no leaving date" do
      assert_raises(RuntimeError, match: /leaving date source/) do
        record(employment_status: "left", left_on: "2025-12-01", left_on_source: "guess")
      end
      assert_raises(RuntimeError, match: /needs a leaving date/) { record(employment_status: "left", left_on_source: "first_recorded") }
    end

    should "refuse a person as their own manager" do
      assert_raises(RuntimeError, match: /manage themselves/) { record(manager_id: @person_id) }
    end

    should "refuse an FTE outside (0, 1]" do
      [ 0, 1.2, "lots" ].each do |fte|
        assert_raises(RuntimeError, match: /FTE/) { OrgGraph::PersonAggregate.new.record(@person_id, **PROVENANCE, employment_status: "employed", fte: fte) }
      end
    end

    should "refuse a field it does not name" do
      assert_raises(ArgumentError) { record(email: "someone@example.com") }
    end
  end

  context "a change" do
    should "refuse a person never recorded" do
      assert_raises(RuntimeError, match: /not recorded/) { @aggregate.change_title("Engineer", **PROVENANCE) }
    end

    should "write nothing when the fact already holds" do
      record(title: "Engineer", site: "Sydney", country: "Australia")
      @aggregate.change_title(" Engineer ", **PROVENANCE)
      @aggregate.change_site(site: "Sydney", country: "Australia", **PROVENANCE)
      @aggregate.change_manager(nil, **PROVENANCE)

      assert_equal [ OrgGraph::Events::PersonRecorded ], events.map(&:class)
    end

    should "write the new value when it differs" do
      record(manager_id: @manager_id)
      @aggregate.change_manager(nil, provider: "espalia", effective_on: "2026-12-01")

      event = events.last
      assert_kind_of OrgGraph::Events::ManagerChanged, event
      assert_nil event.data[:manager_id]
      assert_equal "espalia", event.data[:provider]
      assert_equal "2026-12-01", event.data[:effective_on]
    end

    should "compare against the latest change, not the first record" do
      record(title: "Engineer")
      @aggregate.change_title("Senior Engineer", **PROVENANCE)
      @aggregate.change_title("Senior Engineer", **PROVENANCE)
      @aggregate.change_title("Engineer", **PROVENANCE)

      assert_equal [ "Senior Engineer", "Engineer" ], events.drop(1).map { |e| e.data[:title] }
    end

    should "write the same value again when another provider supplies it" do
      record(title: "Lead")
      @aggregate.change_title("Lead", provider: "espalia", effective_on: "2026-11-02")

      assert_equal "espalia", events.last.data[:provider]
      assert_kind_of OrgGraph::Events::TitleChanged, events.last
    end

    should "treat a blank FTE as none" do
      record(fte: 1)
      @aggregate.change_employment(fte: "", employment_type: nil, **PROVENANCE)

      assert_nil events.last.data[:fte]
    end

    should "validate its provenance even when nothing changed" do
      record(title: "Engineer")
      assert_raises(RuntimeError, match: /Unknown provider/) do
        @aggregate.change_title("Engineer", provider: "workday", effective_on: "2026-11-01")
      end
    end
  end

  context "employment status" do
    should "move a pending person to employed on joining" do
      record(employment_status: "pending")
      @aggregate.join(**PROVENANCE)
      @aggregate.join(**PROVENANCE)

      assert_equal [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonJoined ], events.map(&:class)
    end

    should "let an employed person leave once and return" do
      record
      @aggregate.leave(**PROVENANCE)
      @aggregate.leave(**PROVENANCE)
      @aggregate.return_to_work(**PROVENANCE)

      assert_equal [ OrgGraph::Events::PersonRecorded, OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ],
        events.map(&:class)
    end

    should "let a hire who never started leave" do
      record(employment_status: "pending")
      @aggregate.leave(**PROVENANCE)

      assert_kind_of OrgGraph::Events::PersonLeft, events.last
    end

    should "write a corrected date as a new event, and a repeated one as nothing" do
      record
      @aggregate.leave(provider: "hibob", effective_on: "2026-11-30")
      @aggregate.leave(provider: "hibob", effective_on: "2026-11-30")
      @aggregate.leave(provider: "hibob", effective_on: "2026-12-15")

      assert_equal [ "2026-11-30", "2026-12-15" ], events.drop(1).map { |e| e.data[:effective_on] }
    end

    should "refuse a blank leaving date, whether leaving or correcting one" do
      record
      assert_raises(RuntimeError, match: /Effective date can't be blank/) do
        @aggregate.leave(provider: "hibob", effective_on: nil)
      end

      @aggregate.leave(provider: "hibob", effective_on: "2026-11-30")
      assert_raises(RuntimeError, match: /Effective date can't be blank/) do
        @aggregate.mark_leaving(provider: "espalia", effective_on: "")
      end
    end

    should "refuse an employed person leaving before their start date" do
      record(started_on: "2026-11-10")
      assert_raises(RuntimeError, match: /They started on 2026-11-10, the earliest leaving date/) do
        @aggregate.leave(provider: "hibob", effective_on: "2026-11-01")
      end

      joined = OrgGraph::PersonAggregate.new
      joined.record(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-11-01")
      joined.join(provider: "hibob", effective_on: "2026-11-20")
      assert_raises(RuntimeError, match: /They started on 2026-11-20, the earliest leaving date/) do
        joined.leave(provider: "hibob", effective_on: "2026-11-15")
      end
    end

    should "write a status repeated by another provider as a handover" do
      record
      @aggregate.leave(provider: "hibob", effective_on: "2026-11-30")
      @aggregate.leave(provider: "espalia", effective_on: "2026-11-30")
      @aggregate.leave(provider: "espalia", effective_on: "2026-11-30")

      assert_equal [ "hibob", "espalia" ], events.drop(1).map { |e| e.data[:provider] }
    end

    should "refuse a corrected leaving date before the start date, unless they never started" do
      record(started_on: "2026-11-10")
      @aggregate.leave(provider: "hibob", effective_on: "2026-11-30")
      assert_raises(RuntimeError, match: /They started on 2026-11-10, the earliest leaving date/) do
        @aggregate.leave(provider: "hibob", effective_on: "2026-11-01")
      end

      dropout = OrgGraph::PersonAggregate.new
      dropout.record(@person_id, **PROVENANCE, employment_status: "pending", started_on: "2026-11-10")
      dropout.leave(provider: "hibob", effective_on: "2026-11-05")
      dropout.leave(provider: "hibob", effective_on: "2026-11-01")
      assert_equal [ "2026-11-05", "2026-11-01" ], dropout.unpublished_events.drop(1).map { |e| e.data[:effective_on] }
    end

    should "write nothing when joining someone recorded as employed" do
      record
      @aggregate.join(**PROVENANCE)

      assert_equal [ OrgGraph::Events::PersonRecorded ], events.map(&:class)
    end

    should "refuse a move the status does not allow" do
      record(employment_status: "pending")
      assert_raises(RuntimeError, match: /from pending to employed/) { @aggregate.return_to_work(**PROVENANCE) }

      left = OrgGraph::PersonAggregate.new
      left.record(@person_id, **PROVENANCE, employment_status: "left")
      assert_raises(RuntimeError, match: /from left to employed/) { left.join(**PROVENANCE) }
    end
  end

  context "#match_status" do
    should "write only the move a reported status needs, never a new date for the same one" do
      record(employment_status: "pending")
      @aggregate.match_status("employed", provider: "hibob", effective_on: "2026-11-02")
      @aggregate.match_status("left", provider: "hibob", effective_on: "2026-11-03")
      @aggregate.match_status("left", provider: "hibob", effective_on: "2026-11-04")
      @aggregate.match_status("employed", provider: "hibob", effective_on: "2026-11-05")

      assert_equal [
        [ OrgGraph::Events::PersonJoined, "2026-11-02" ],
        [ OrgGraph::Events::PersonLeft, "2026-11-03" ],
        [ OrgGraph::Events::PersonReturned, "2026-11-05" ]
      ], events.drop(1).map { |e| [ e.class, e.data[:effective_on] ] }
    end

    should "refuse a status it does not know" do
      record
      assert_raises(RuntimeError) { @aggregate.match_status("retired", **PROVENANCE) }
    end

    should "join on the start date and leave on the termination date the provider holds" do
      record(employment_status: "pending")
      @aggregate.match_status("employed", **PROVENANCE, started_on: "2026-10-20")
      @aggregate.match_status("left", **PROVENANCE, left_on: "2026-10-31")

      assert_equal [ "2026-10-20", "2026-10-31" ], events.drop(1).map { |e| e.data[:effective_on] }
    end

    should "correct a leaver's date to the termination date once it arrives, and write nothing after" do
      record
      @aggregate.match_status("left", provider: "hibob", effective_on: "2026-11-03")
      @aggregate.match_status("left", provider: "hibob", effective_on: "2026-11-04", left_on: "2026-10-31")
      @aggregate.match_status("left", provider: "hibob", effective_on: "2026-11-05", left_on: "2026-10-31")
      @aggregate.match_status("left", provider: "hibob", effective_on: "2026-11-06")

      assert_equal [ "2026-11-03", "2026-10-31" ], events.drop(1).map { |e| e.data[:effective_on] }
    end

    should "correct the leaving date of someone first recorded as a leaver" do
      @aggregate.record(@person_id, **PROVENANCE, employment_status: "left")
      @aggregate.match_status("left", **PROVENANCE, left_on: "2026-10-31")

      assert_equal [ OrgGraph::Events::PersonLeft, "2026-10-31" ], [ events.last.class, events.last.data[:effective_on] ]
    end

    should "date a return by a start date after the leaving, and by the sync day otherwise" do
      record(started_on: "2023-01-15")
      @aggregate.match_status("left", **PROVENANCE, left_on: "2026-06-30")
      @aggregate.match_status("employed", provider: "hibob", effective_on: "2026-11-05", started_on: "2026-11-02")

      other = OrgGraph::PersonAggregate.new
      other.record(@person_id, **PROVENANCE, employment_status: "employed", started_on: "2023-01-15")
      other.match_status("left", **PROVENANCE, left_on: "2026-06-30")
      other.match_status("employed", provider: "hibob", effective_on: "2026-11-05", started_on: "2023-01-15")

      assert_equal "2026-11-02", events.last.data[:effective_on]
      assert_equal "2026-11-05", other.unpublished_events.to_a.last.data[:effective_on]
    end

    should "join a hire reported employed with a start ahead on the sync's date" do
      record(employment_status: "pending")
      @aggregate.match_status("employed", **PROVENANCE, started_on: "2026-12-01")

      assert_equal [ OrgGraph::Events::PersonJoined, "2026-11-01" ], [ events.last.class, events.last.data[:effective_on] ]
    end

    should "return a leaver reported employed with a start ahead on the sync's date" do
      record(started_on: "2023-01-15")
      @aggregate.match_status("left", **PROVENANCE, left_on: "2026-06-30")
      @aggregate.match_status("employed", **PROVENANCE, started_on: "2026-12-01")

      assert_equal [ OrgGraph::Events::PersonReturned, "2026-11-01" ], [ events.last.class, events.last.data[:effective_on] ]
    end

    should "let a leaving made before a start the stream holds move to another date before that start" do
      record(started_on: "2025-06-01")
      @aggregate.change_start_date("2026-11-20", provider: "hibob", today: "2026-11-20")
      @aggregate.match_status("left", **PROVENANCE, left_on: "2026-11-10")

      assert_not @aggregate.leaves_after_start?
      @aggregate.mark_leaving(provider: "espalia", effective_on: "2026-10-28")
      assert_equal [ OrgGraph::Events::PersonLeft, "2026-10-28" ], [ events.last.class, events.last.data[:effective_on] ]
    end

    should "keep a leaver left while a rehire's start date is still ahead" do
      record
      @aggregate.match_status("left", **PROVENANCE)
      @aggregate.match_status("pending", **PROVENANCE, started_on: "2026-12-01")

      assert @aggregate.left?
    end

    should "never move an employed person back to pending" do
      record
      @aggregate.match_status("pending", **PROVENANCE)

      assert_equal [ OrgGraph::Events::PersonRecorded ], events.map(&:class)
    end
  end

  context "#change_start_date" do
    should "supply a start date once, effective on that date, and correct a different one" do
      record
      @aggregate.change_start_date("2023-01-15", **TODAY)
      @aggregate.change_start_date(Date.new(2023, 1, 15), **TODAY)
      @aggregate.change_start_date("2023-02-01", **TODAY)

      assert_equal [ [ "2023-01-15", "2023-01-15" ], [ "2023-02-01", "2023-02-01" ] ],
        events.drop(1).map { |e| e.data.values_at(:effective_on, :started_on) }
    end

    should "write nothing for a blank date or the one the record holds" do
      record(started_on: "2023-01-15")
      @aggregate.change_start_date(nil, **TODAY)
      @aggregate.change_start_date("2023-01-15", **TODAY)

      assert_equal 1, events.size
    end

    context "for someone back from a time away (#1098)" do
      setup do
        record(started_on: "2025-01-01")
        @aggregate.leave(provider: "hibob", effective_on: "2026-04-30")
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.change_start_date("2026-06-01", **TODAY)
      end

      should "write nothing for a start their HR system dates before the leaving, keeping the one History shows" do
        assert_no_difference -> { events.size } do
          @aggregate.change_start_date("2025-01-01", **TODAY)
        end

        assert_equal Date.new(2026, 6, 1), @aggregate.recorded_start
        assert_includes OrgGraph::Projections::History.employment_status(events), [ Date.new(2026, 6, 1), "employed" ]
      end

      should "refuse Espalia's start dated before the leaving" do
        assert_raises(RuntimeError, match: "Can't change the start date to 2025-01-01: it comes before their time away from 2026-05-01") do
          @aggregate.change_start_date("2025-01-01", provider: "espalia", today: "2026-11-01")
        end
      end
    end

    context "for someone away (#1115)" do
      setup do
        record(started_on: "2025-01-01")
        @aggregate.leave(provider: "hibob", effective_on: "2026-04-30")
      end

      should "keep a start recorded since the leaving for the next spell, showing the closed spell's" do
        @aggregate.change_start_date("2026-06-01", **TODAY)

        assert_equal [ Date.new(2026, 6, 1), Date.new(2025, 1, 1) ], [ @aggregate.recorded_start, @aggregate.shown_start ]
        assert_includes OrgGraph::Projections::History.employment_status(events), [ Date.new(2025, 1, 1), "employed" ]
      end

      should "show the closed spell's start for a start dated before the leaving" do
        @aggregate.change_start_date("2025-03-01", **TODAY)

        assert_equal [ Date.new(2025, 3, 1), Date.new(2025, 1, 1) ], [ @aggregate.recorded_start, @aggregate.shown_start ]
      end

      should "still refuse a leaving before a start recorded before the leaving, later than the one History shows" do
        @aggregate.change_start_date("2025-03-01", **TODAY)

        assert_raises(RuntimeError, match: /They started on 2025-03-01, the earliest leaving date/) do
          @aggregate.leave(provider: "hibob", effective_on: "2025-02-01")
        end
      end

      should "refuse a leaving before the start History shows when a start is recorded since the leaving" do
        @aggregate.change_start_date("2026-06-01", **TODAY)

        assert_raises(RuntimeError, match: /They started on 2025-01-01, the earliest leaving date/) do
          @aggregate.leave(provider: "hibob", effective_on: "2024-06-01")
        end
      end

      should "leave the return its own floor when History dates the spell from a later start" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.change_start_date("2026-07-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")
        @aggregate.change_start_date("2026-10-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-05-31")

        assert_equal Date.new(2026, 5, 31), @aggregate.left_on
      end

      should "still refuse a leaving before that return's floor when History dates the spell from a later start" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.change_start_date("2026-07-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")
        @aggregate.change_start_date("2026-10-01", **TODAY)

        assert_raises(RuntimeError, match: "so the earliest leaving date is 2026-05-31") do
          @aggregate.leave(provider: "hibob", effective_on: "2026-05-30")
        end
        assert_equal Date.new(2026, 8, 31), @aggregate.left_on
      end

      should "leave the return its own floor when the closed spell began at a return" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")
        @aggregate.change_start_date("2026-10-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-05-31")

        assert_equal Date.new(2026, 5, 31), @aggregate.left_on
      end

      should "accept a leaving that withdraws the return before the start after it" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.change_start_date("2026-07-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")
        @aggregate.leave(provider: "hibob", effective_on: "2026-05-31")

        assert_equal Date.new(2026, 5, 31), @aggregate.left_on
      end

      should "refuse a leaving between the return and the start after it" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.change_start_date("2026-07-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")
        @aggregate.change_start_date("2026-10-01", **TODAY)

        assert_raises(RuntimeError, match: "They returned on 2026-06-01 and their time back starts on 2026-07-01, so a leaving can't fall between those dates. " \
                                            "A leaving on 2026-05-31 withdraws the return instead") do
          @aggregate.leave(provider: "hibob", effective_on: "2026-06-15")
        end
        assert_equal Date.new(2026, 8, 31), @aggregate.left_on
      end

      should "refuse a leaving between the return and the start after it before a later start is recorded too" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.change_start_date("2026-07-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")

        assert_raises(RuntimeError, match: "so a leaving can't fall between those dates") do
          @aggregate.leave(provider: "hibob", effective_on: "2026-06-15")
        end
      end

      should "bring back the earlier of two withdrawn returns with its own time back when the later one was replaced" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-03-01")
        @aggregate.leave(provider: "hibob", effective_on: "2026-04-30")
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-05-20")
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")
        @aggregate.send(:apply, OrgGraph::Events::PersonLeft.new(data: { provider: "hibob", effective_on: "2026-02-15" }))

        @aggregate.leave(provider: "hibob", effective_on: "2026-04-30")

        assert_equal Date.new(2026, 4, 30), @aggregate.left_on
        assert_equal Date.new(2026, 3, 1), @aggregate.returned_on
      end

      should "show the same absence in History as the record once a leaving withdraws the return before a later start" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")
        @aggregate.change_start_date("2026-07-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-08-31")
        @aggregate.change_start_date("2026-10-01", **TODAY)
        @aggregate.leave(provider: "hibob", effective_on: "2026-05-31")

        assert_nil @aggregate.returned_on
        assert_equal [ [ Date.new(2025, 1, 1), "employed" ], [ Date.new(2026, 5, 1), "left" ] ],
                     OrgGraph::Projections::History.employment_status(events).last(2)
      end

      should "show the recorded start once they return" do
        @aggregate.change_start_date("2026-06-01", **TODAY)
        @aggregate.return_to_work(provider: "hibob", effective_on: "2026-06-01")

        assert_equal [ Date.new(2026, 6, 1) ] * 2, [ @aggregate.recorded_start, @aggregate.shown_start ]
      end
    end

    should "hold the new start date when checking a leaving date" do
      record
      @aggregate.change_start_date("2026-11-10", provider: "hibob", today: "2026-11-10")

      assert_raises(RuntimeError, match: /They started on 2026-11-10, the earliest leaving date/) do
        @aggregate.leave(provider: "hibob", effective_on: "2026-11-01")
      end
    end
  end

  context "memberships" do
    setup do
      @squad = SecureRandom.uuid_v7
      @guild = SecureRandom.uuid_v7
      record
    end

    should "let a person be in several units, each with its own allocation and role" do
      @aggregate.set_membership(@squad, allocation: "0.6", role: " Tech lead ", **PROVENANCE)
      @aggregate.set_membership(@guild.upcase, allocation: 0.4, **PROVENANCE)

      squad, guild = events.drop(1)
      assert_equal [ OrgGraph::Events::MembershipSet ] * 2, [ squad.class, guild.class ]
      assert_equal({ person_id: @person_id, unit_id: @squad, allocation: 0.6, role: "Tech lead", provider: "hibob",
                     effective_on: "2026-11-01", set_by_id: nil, changed_back_id: nil },
        squad.data.symbolize_keys)
      assert_equal @guild, guild.data[:unit_id]
      assert_nil guild.data[:role]
    end

    should "carry the actor and the plan change" do
      actor = SecureRandom.uuid_v7
      plan = OrgGraph::PlanReference.new(plan_change_id: "chg-1")
      @aggregate.within_plan(plan) do
        @aggregate.set_membership(@squad, provider: "espalia", effective_on: "2026-11-02", set_by_id: actor)
      end
      @aggregate.end_membership(@squad, provider: "espalia", effective_on: "2026-12-31", ended_by_id: actor)

      set, ended = events.drop(1)
      assert_equal [ "espalia", "2026-11-02", actor, "chg-1" ], set.data.values_at(:provider, :effective_on, :set_by_id, :plan_change_id)
      assert_equal [ @squad, "2026-12-31", actor ], ended.data.values_at(:unit_id, :effective_on, :ended_by_id)
    end

    should "write nothing for the same terms from the same provider, whatever the date" do
      @aggregate.set_membership(@squad, allocation: 1, role: "Engineer", **PROVENANCE)
      @aggregate.set_membership(@squad, allocation: 1.0, role: "Engineer", provider: "hibob", effective_on: "2026-12-01")

      assert_equal 1, events.count { |event| event.is_a?(OrgGraph::Events::MembershipSet) }
    end

    should "write new terms, or a handover to another provider" do
      @aggregate.set_membership(@squad, allocation: 1, **PROVENANCE)
      @aggregate.set_membership(@squad, allocation: 0.5, **PROVENANCE)
      @aggregate.set_membership(@squad, allocation: 0.5, provider: "espalia", effective_on: "2026-11-01")

      assert_equal [ 1.0, 0.5, 0.5 ], events.drop(1).map { |event| event.data[:allocation] }
    end

    should "end one membership and leave the others" do
      @aggregate.set_membership(@squad, **PROVENANCE)
      @aggregate.set_membership(@guild, **PROVENANCE)
      @aggregate.end_membership(@squad, **PROVENANCE)

      assert_raises(RuntimeError, match: /Not a member/) { @aggregate.end_membership(@squad, **PROVENANCE) }
      assert_nothing_raised { @aggregate.end_membership(@guild, **PROVENANCE) }
    end

    should "let a person rejoin a unit they left" do
      @aggregate.set_membership(@squad, **PROVENANCE)
      @aggregate.end_membership(@squad, **PROVENANCE)
      @aggregate.set_membership(@squad, **PROVENANCE)

      assert_equal [ OrgGraph::Events::MembershipSet, OrgGraph::Events::MembershipEnded, OrgGraph::Events::MembershipSet ],
        events.drop(1).map(&:class)
    end

    should "refuse to end a membership before its last change, by date" do
      @aggregate.set_membership(@squad, allocation: 1, provider: "hibob", effective_on: "2026-03-01")
      @aggregate.set_membership(@squad, allocation: 0.5, provider: "hibob", effective_on: "2026-06-01")

      assert_raises(RuntimeError, match: /end before its last change on 2026-06-01/) do
        @aggregate.end_membership(@squad, provider: "hibob", effective_on: "2026-04-01")
      end
      assert_nothing_raised { @aggregate.end_membership(@squad, provider: "hibob", effective_on: "2026-06-01") }
    end

    should "refuse an allocation outside (0, 1], a bad unit id or provider, and a person who has left" do
      assert_raises(RuntimeError, match: /at most 1/) { @aggregate.set_membership(@squad, allocation: 1.5, **PROVENANCE) }
      assert_raises(RuntimeError, match: /at most 1/) { @aggregate.set_membership(@squad, allocation: 0, **PROVENANCE) }
      assert_raises(RuntimeError, match: /Invalid Allocation/) { @aggregate.set_membership(@squad, allocation: "half", **PROVENANCE) }
      assert_raises(RuntimeError, match: /must be a UUID/) { @aggregate.set_membership("squad", **PROVENANCE) }
      assert_raises(RuntimeError, match: /Unknown provider/) { @aggregate.set_membership(@squad, provider: "x", effective_on: "2026-11-01") }

      @aggregate.leave(**PROVENANCE)
      assert_raises(RuntimeError, match: /has left/) { @aggregate.set_membership(@squad, **PROVENANCE) }
    end

    should "accept a backdated change, still ending no earlier than the latest one" do
      @aggregate.set_membership(@squad, allocation: 1, provider: "hibob", effective_on: "2026-03-01")
      @aggregate.set_membership(@squad, allocation: 0.5, provider: "hibob", effective_on: "2026-02-01")

      assert_equal "2026-02-01", events.last.data[:effective_on]
      assert_raises(RuntimeError, match: /last change on 2026-03-01/) do
        @aggregate.end_membership(@squad, provider: "hibob", effective_on: "2026-02-15")
      end
      assert_nothing_raised { @aggregate.end_membership(@squad, provider: "hibob", effective_on: "2026-03-01") }
    end

    should "refuse to restart a membership before the last one ended, and allow it from that day" do
      @aggregate.set_membership(@squad, provider: "hibob", effective_on: "2026-03-01")
      @aggregate.end_membership(@squad, provider: "hibob", effective_on: "2026-06-30")

      assert_raises(RuntimeError, match: /restart before the last one ended on 2026-06-30/) do
        @aggregate.set_membership(@squad, provider: "hibob", effective_on: "2026-05-01")
      end
      assert_nothing_raised { @aggregate.set_membership(@squad, provider: "hibob", effective_on: "2026-06-30") }
      assert_nothing_raised { @aggregate.set_membership(@guild, provider: "hibob", effective_on: "2026-05-01") }
      assert_raises(RuntimeError, match: /restart before the last one ended/) do
        @aggregate.set_membership(@squad, allocation: 0.5, provider: "hibob", effective_on: "2026-05-01")
      end
    end

    should "date a move after the membership's last change, and after the destination's last end" do
      @aggregate.set_membership(@squad, provider: "hibob", effective_on: "2026-01-01")
      @aggregate.set_membership(@squad, allocation: 0.5, provider: "hibob", effective_on: "2026-03-01")
      @aggregate.set_membership(@guild, provider: "hibob", effective_on: "2026-01-01")
      @aggregate.end_membership(@guild, provider: "hibob", effective_on: "2026-06-30")

      assert_raises(RuntimeError, match: /move before its last change on 2026-03-01/) do
        @aggregate.move_membership(@squad, @guild, effective_on: "2026-02-01")
      end
      assert_raises(RuntimeError, match: /restart before the last one ended on 2026-06-30/) do
        @aggregate.move_membership(@squad, @guild, effective_on: "2026-05-01")
      end

      @aggregate.move_membership(@squad, @guild, effective_on: "2026-07-01")
      assert_raises(RuntimeError, match: /end before its last change on 2026-07-01/) do
        @aggregate.end_membership(@guild, provider: "hibob", effective_on: "2026-06-30")
      end
      assert_raises(RuntimeError, match: /restart before the last one ended on 2026-07-01/) do
        @aggregate.set_membership(@squad, provider: "hibob", effective_on: "2026-06-01")
      end
    end

    should "replay the dates from the stream, so a reloaded person keeps the same rules" do
      @aggregate.set_membership(@squad, provider: "hibob", effective_on: "2026-03-01")
      @aggregate.end_membership(@squad, provider: "hibob", effective_on: "2026-06-30")
      @aggregate.set_membership(@guild, allocation: 1, provider: "hibob", effective_on: "2026-07-01")

      reloaded = OrgGraph::PersonAggregate.new
      events.each { |event| reloaded.apply(event) }

      assert_raises(RuntimeError, match: /restart/) { reloaded.set_membership(@squad, provider: "hibob", effective_on: "2026-06-01") }
      assert_raises(RuntimeError, match: /last change/) { reloaded.end_membership(@guild, provider: "hibob", effective_on: "2026-06-01") }
    end

    should "place a hire before they start, and refuse a person not yet recorded" do
      pending = OrgGraph::PersonAggregate.new
      assert_raises(RuntimeError, match: /not recorded/) { pending.set_membership(@squad, **PROVENANCE) }

      pending.record(@person_id, **PROVENANCE, employment_status: "pending")
      assert_nothing_raised { pending.set_membership(@squad, **PROVENANCE) }
    end

    context "ends a leaving made" do
      setup do
        @aggregate.set_membership(@squad, provider: "espalia", effective_on: "2026-11-01")
        @aggregate.set_membership(@guild, provider: "espalia", effective_on: "2026-12-15")
        @aggregate.leave(provider: "hibob", effective_on: "2026-12-01")
        @aggregate.end_memberships(effective_on: "2026-12-01")
      end

      should "hold each end with the day its membership last changed" do
        assert_equal({ @squad => { ended_on: Date.new(2026, 12, 1), last_change: Date.new(2026, 11, 1) },
                       @guild => { ended_on: Date.new(2026, 12, 15), last_change: Date.new(2026, 12, 15) } },
                     @aggregate.leaving_ends)
      end

      should "keep holding an end after it moves, at its new day" do
        @aggregate.apply(OrgGraph::Events::MembershipEndMoved.new(data: { person_id: @person_id, unit_id: @squad,
          provider: "espalia", effective_on: "2026-12-20", was_on: "2026-12-01" }))

        assert_equal Date.new(2026, 12, 20), @aggregate.leaving_ends.dig(@squad, :ended_on)
        @aggregate.return_to_work(provider: "hibob", effective_on: "2027-01-01")
        assert_raises(RuntimeError, match: /before the last one ended on 2026-12-20/) do
          @aggregate.set_membership(@squad, provider: "espalia", effective_on: "2026-12-19")
        end
      end

      should "forget them all when the person returns" do
        @aggregate.return_to_work(provider: "hibob", effective_on: "2027-01-01")

        assert_empty @aggregate.leaving_ends
      end

      should "forget an end once anything else changes that unit" do
        @aggregate.apply(OrgGraph::Events::MembershipSet.new(data: { person_id: @person_id, unit_id: @squad,
          provider: "espalia", effective_on: "2026-12-01", changed_back_id: SecureRandom.uuid_v7 }))

        assert_equal [ @guild ], @aggregate.leaving_ends.keys
      end

      should "still read every other end after a change-back withdraws one" do
        guild_end = @aggregate.unpublished_events.find do
          it.is_a?(OrgGraph::Events::MembershipEnded) && it.data[:unit_id] == @guild
        end
        @aggregate.apply(OrgGraph::Events::MembershipSet.new(data: { person_id: @person_id, unit_id: @guild,
          provider: "espalia", effective_on: "2026-12-15", changed_back_id: guild_end.event_id }))

        assert_equal({ @squad => { ended_on: Date.new(2026, 12, 1), last_change: Date.new(2026, 11, 1) } },
                     @aggregate.leaving_ends)
      end
    end

    should "hold no end someone made by hand or changed back, even on the leaving date" do
      @aggregate.set_membership(@squad, provider: "espalia", effective_on: "2026-11-01")
      @aggregate.set_membership(@guild, provider: "espalia", effective_on: "2026-11-01")
      @aggregate.leave(provider: "hibob", effective_on: "2026-12-01")
      @aggregate.end_membership(@squad, provider: "espalia", effective_on: "2026-12-01", ended_by_id: SecureRandom.uuid_v7)
      @aggregate.end_membership(@guild, provider: "espalia", effective_on: "2026-12-01", changed_back_id: SecureRandom.uuid_v7)

      assert_empty @aggregate.leaving_ends
    end

    should "hold no end made before the leaving" do
      @aggregate.set_membership(@squad, provider: "espalia", effective_on: "2026-11-01")
      @aggregate.end_membership(@squad, provider: "espalia", effective_on: "2026-11-20")
      @aggregate.leave(provider: "hibob", effective_on: "2026-12-01")
      @aggregate.end_memberships(effective_on: "2026-12-01")

      assert_empty @aggregate.leaving_ends
    end
  end

  context "#forget" do
    setup do
      record
      @aggregate.leave(**PROVENANCE)
    end

    should "record the erasure as Espalia's, with its reason and period" do
      @aggregate.forget(effective_on: "2033-06-01", reason: "retention", retention_years: 7)

      forgotten = events.last
      assert_kind_of OrgGraph::Events::PersonForgotten, forgotten
      assert_equal({ person_id: @person_id, provider: "espalia", effective_on: "2033-06-01", reason: "retention",
                     retention_years: 7, requested_by_id: nil }, forgotten.data)
    end

    should "end a membership leaving left open before the erasure" do
      squad = SecureRandom.uuid_v7
      member = OrgGraph::PersonAggregate.new
      member.record(@person_id, **PROVENANCE, employment_status: "employed")
      member.set_membership(squad, **PROVENANCE)
      member.leave(**PROVENANCE)

      member.forget(effective_on: "2033-06-01", reason: "retention")

      ended, forgotten = member.unpublished_events.to_a.last(2)
      assert_equal [ OrgGraph::Events::MembershipEnded, OrgGraph::Events::PersonForgotten ], [ ended.class, forgotten.class ]
      assert_equal squad, ended.data[:unit_id]
    end

    should "name who asked for a request" do
      assert_raises(RuntimeError, match: /who asked/) { @aggregate.forget(effective_on: "2027-01-01", reason: "request") }

      @aggregate.forget(effective_on: "2027-01-01", reason: "request", requested_by_id: "tnu_admin")
      assert_equal "tnu_admin", events.last.data[:requested_by_id]
    end

    should "refuse anyone who has not left" do
      employed = OrgGraph::PersonAggregate.new
      employed.record(@person_id, **PROVENANCE, employment_status: "employed")

      assert_raises(RuntimeError, match: /has left/) { employed.forget(effective_on: "2033-06-01", reason: "retention") }
    end

    should "refuse an unknown reason" do
      assert_raises(RuntimeError, match: /Invalid reason/) { @aggregate.forget(effective_on: "2033-06-01", reason: "tidy") }
    end

    should "write nothing the second time, and nothing at all afterwards" do
      @aggregate.forget(effective_on: "2033-06-01", reason: "retention")
      reloaded = OrgGraph::PersonAggregate.new
      events.each { |event| reloaded.apply(event) }

      assert_no_difference -> { reloaded.unpublished_events.count } do
        reloaded.forget(effective_on: "2033-06-02", reason: "retention")
      end
      assert_raises(RuntimeError, match: /forgotten/) { reloaded.return_to_work(**PROVENANCE) }
      assert_raises(RuntimeError, match: /forgotten/) { reloaded.match_status("left", **PROVENANCE, left_on: "2026-01-01") }
      assert_raises(RuntimeError, match: /forgotten/) { reloaded.change_title("Engineer", **PROVENANCE) }
    end
  end
end
