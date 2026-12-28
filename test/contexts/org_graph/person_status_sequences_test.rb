# frozen_string_literal: true

require "test_helper"

# Tries every sequence of three status commands over six dates and checks each
# accepted step against History's fold, so the settle and the refusal are held
# to the projection rather than to cases found one at a time. The dates sit a
# day apart around each leaving, where a return turns from cancelling to not.
# Two seeds open with a return and with a start dated in the absence, so their
# walks reach a fourth command. An HRIS resends the start it last sent, as
# every sync does, and either source can send a start a month after the latest
# return. Espalia's correction of the start of someone who has never left is
# held to the facts recorded under it, as a corrected return is. Any start
# change for someone back on a return leaves a start History shows. About 55,900
# steps in fifteen seconds; ORG_GRAPH_SEQUENCE_LENGTH=4 walks many more.
class OrgGraph::PersonStatusSequencesTest < ActiveSupport::TestCase
  Events = OrgGraph::Events
  History = OrgGraph::Projections::History
  PERSON_ID = "0193a4c2-0000-7000-8000-000000000001"
  DATES = %w[2026-01-01 2026-02-01 2026-02-02 2026-03-01 2026-03-02 2026-04-01].freeze
  LENGTH = Integer(ENV.fetch("ORG_GRAPH_SEQUENCE_LENGTH", 3))
  SEEDS = [ [ "employed", nil, nil ], [ "left", DATES[1], nil ], [ "left", nil, nil ],
            [ "left", DATES[1], [ :return, DATES[3] ] ], [ "left", DATES[1], [ :start, DATES[1] ] ] ].freeze
  UNIT_ID = "0193a4c2-0000-7000-8000-000000000002"
  COMMANDS = (DATES.flat_map { |on| %i[leave return start correct_start fact membership].map { [ it, on ] } } +
              [ [ :resend, nil ], [ :start_after_return, "hibob" ], [ :start_after_return, "espalia" ] ]).freeze
  FACTS = %i[fact membership].freeze
  START_CHANGES = %i[start resend start_after_return].freeze

  def command(person, (name, on))
    case name
    when :leave then person.mark_leaving(provider: "espalia", effective_on: on)
    when :return then person.return_to_work(provider: "espalia", effective_on: on)
    when :start then person.change_start_date(on, provider: "espalia", today: "2027-01-01")
    when :correct_start then person.correct_start(on, today: "2027-01-01")
    when :fact then person.change_title("Title #{on}", provider: "espalia", effective_on: on)
    when :membership then person.set_membership(UNIT_ID, provider: "espalia", effective_on: on, allocation: 1.0)
    when :resend then person.change_start_date(sent_start(person), provider: "hibob", today: "2027-01-01")
    when :start_after_return then person.change_start_date(month_after_return(person), provider: on, today: "2027-01-01")
    end
  end

  def month_after_return(person)
    returned = person.unpublished_events.to_a.grep(Events::PersonReturned).last
    (Date.iso8601(returned.data[:effective_on]) + 30).iso8601 if returned
  end

  def sent_start(person)
    person.unpublished_events.to_a.reverse.filter_map do |event|
      case event
      when Events::PersonRecorded then event.data[:started_on]
      when Events::StartDateChanged then event.data[:started_on] unless event.data[:settles_return]
      end
    end.first
  end

  # AggregateRoot's own marshalling leaves out the events not yet stored.
  def copy(person, dump)
    Marshal.load(dump).tap do
      it.instance_variable_set(:@unpublished_events, person.unpublished_events.to_a)
      it.instance_variable_set(:@version, person.version)
    end
  end

  def last_status_change(person)
    person.unpublished_events.to_a.reverse.find { [ Events::PersonJoined, Events::PersonLeft, Events::PersonReturned ].include?(it.class) }
  end

  def fold(person) = History.employment_status(person.unpublished_events.select { History::STATUS_EVENTS.include?(it.class) })

  def status_on(points, on) = points.select { |from, _| from.nil? || from <= Date.iso8601(on) }.last&.last

  def walk(person, sequence, settled, depth = 0, &)
    return if depth == LENGTH

    under_return = last_status_change(person).is_a?(Events::PersonReturned)
    correctable = person.start_correctable?
    before = fold(person)
    dump = Marshal.dump(person)
    COMMANDS.each do |step|
      next if FACTS.include?(step.first) && !under_return && !correctable
      next if step.first == :correct_start && !correctable

      after = copy(person, dump)
      replacing = step.first == :return && under_return
      count = person.unpublished_events.size
      begin
        command(after, step)
      rescue RuntimeError
        next
      end
      next if after.unpublished_events.size == count

      corrected = replacing && after.unpublished_events.to_a[count].is_a?(Events::PersonReturned)
      now_settled = corrected || (settled && (FACTS + START_CHANGES).include?(step.first))
      checked = corrected || step.first == :correct_start || (settled && START_CHANGES.include?(step.first))
      yield after, sequence + [ step ], before, (count if checked), now_settled
      walk(after, sequence + [ step ], now_settled, depth + 1, &)
    end
  end

  # A fact recorded since the first of a run of returns, where the run's latest
  # return is replaced, or since the record of someone who has never left.
  def facts_in_spell(events)
    leaving = events.rindex { it.is_a?(Events::PersonLeft) || it.is_a?(Events::PersonRecorded) }
    first_return = events.each_index.find { |i| i > leaving && events[i].is_a?(Events::PersonReturned) }
    first_return ||= leaving if events[leaving].is_a?(Events::PersonRecorded)
    return [] unless first_return

    events.drop(first_return).select { [ Events::TitleChanged, Events::MembershipSet ].include?(it.class) }.map { it.data[:effective_on] }
  end

  should "agree with History on employment after every accepted status command" do
    breaks = Hash.new { |breaks, name| breaks[name] = [] }
    walked = 0
    SEEDS.each do |status, left_on, first|
      person = OrgGraph::PersonAggregate.new
      person.record(PERSON_ID, provider: "espalia", effective_on: DATES[0], employment_status: status, started_on: DATES[0], left_on:)
      command(person, first) if first
      walk(person, [ [ :record, status, left_on ], first ].compact, false) do |after, sequence, before, checked_at, settled|
        walked += 1
        events = after.unpublished_events.to_a
        points = fold(after)
        spell = points.reverse.take_while { _2 == "employed" }.map(&:first)
        started_on = after.recorded_start
        breaks[:pending_after_return] << sequence if events.grep(Events::PersonReturned).any? && points.last&.last == "pending"
        if settled && started_on && spell.any?
          breaks[:start_not_shown] << sequence unless points.any? { |from, status| status == "employed" && from == started_on }
          settle = events.reverse.find { it.is_a?(Events::StartDateChanged) && it.data[:settles_return] }
          settles_latest = settle && settle.data[:settles_return] == events.grep(Events::PersonReturned).last.event_id
          breaks[:settle_outside_spell] << sequence if settles_latest && !spell.include?(started_on)
        end
        if START_CHANGES.include?(sequence.last.first) && after.since_return? && started_on
          breaks[:start_after_return_not_shown] << sequence unless points.any? { |from, status| status == "employed" && from == started_on }
        end
        if START_CHANGES.include?(sequence.last.first) && after.left? && after.recorded_start
          shown = points.reverse.drop_while { _2 != "employed" }.take_while { _2 == "employed" }.last&.first
          breaks[:leaver_start_not_shown] << sequence unless after.shown_start == shown
        end
        next unless checked_at

        facts_in_spell(events.take(checked_at)).each do |on|
          breaks[:fact_left_out_of_employment] << sequence if status_on(before, on) == "employed" && status_on(points, on) != "employed"
        end
      end
    end

    assert_operator walked, :>, 45_000
    assert_empty breaks.transform_values { it.min_by(&:size) }
  end
end
