# frozen_string_literal: true

require "test_helper"

# Draws short sequences of the commands that withdraw and bring back a return
# (a leaving, its corrections, a return and its replacement, a retirement, its
# change back, a move) and holds the person's membership ends and refusals to
# what the return cleared, through the command handler so each step loads from
# the stream. ORG_GRAPH_SEQUENCE_SEED and ORG_GRAPH_SEQUENCES draw others.
class OrgGraph::WithdrawnReturnSequencesTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include OlderOrgGraphStreams

  SYSTEM = OrgGraph::Authorization::SYSTEM
  SEED = Integer(ENV.fetch("ORG_GRAPH_SEQUENCE_SEED", 978))
  SEQUENCES = Integer(ENV.fetch("ORG_GRAPH_SEQUENCES", 60))
  LENGTH = 9
  LEAVINGS = [ -120, -98, -96, -95, -92, -90, -85, -80, -61, -60, -50, -41, -40, -30 ].freeze
  RETURNS = [ -70, -60, -45, -40, -30 ].freeze
  RETIREMENTS = [ -97, -95, -92, -80 ].freeze
  MOVES = [ -75, -45 ].freeze
  SYNC_RETURNS = [ -95, -70, -61, -45, -30 ].freeze
  SYNC_LEAVINGS = [ -96, -65, -50 ].freeze
  # A sync's return has no floor, so only it dates a return before the leaving it follows.
  SYNC_STEPS = { sync_return: :return, sync_leave: :leave }.freeze

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    in_tenant { @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
  end

  teardown { ActsAsTenant.current_tenant = nil }

  # The sequences of the tests each fix to this state came with, each after
  # whether the fix was to accept its last step, or :every for every step.
  KNOWN = [
    [ false, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :return, -40 ], [ :leave, -41 ], [ :leave, -30 ] ],
    [ false, [ :leave, -90 ], [ :retire, -95 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -50 ] ],
    [ false, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -95 ], [ :retire, -92 ], [ :leave, -50 ] ],
    [ true, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -95 ], [ :retire, -97 ], [ :leave, -96 ] ],
    [ false, [ :leave, -90 ], [ :retire, -95 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -98 ], [ :leave, -50 ] ],
    [ false, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -92 ], [ :retire, -92 ], [ :leave, -50 ] ],
    [ true, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -95 ], [ :retire, -97 ], [ :leave, -85 ], [ :leave, -96 ] ],
    [ true, [ :leave, -90 ], [ :retire, -95 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -98 ], [ :leave, -50 ], [ :leave, -61 ],
      [ :leave, -98 ] ],
    [ true, [ :leave, -90 ], [ :retire, -95 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -98 ], [ :leave, -50 ], [ :change_back ],
      [ :leave, -61 ], [ :leave, -98 ] ],
    [ true, [ :leave, -90 ], [ :retire, -95 ], [ :return, -60 ], [ :leave, -61 ], [ :change_back ], [ :leave, -98 ] ],
    [ true, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -95 ], [ :leave, -30 ] ],
    [ true, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -80 ], [ :retire, -92 ], [ :leave, -50 ], [ :change_back ] ],
    [ true, [ :leave, -90 ], [ :retire, -95 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -93 ], [ :leave, -50 ], [ :leave, -61 ],
      [ :leave, -50 ], [ :change_back ] ],
    [ true, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :retire, -95 ], [ :change_back ], [ :leave, -98 ] ],
    [ true, [ :leave, -90 ], [ :retire, -95 ], [ :return, -60 ], [ :leave, -61 ], [ :change_back ], [ :leave, -98 ] ],
    [ true, [ :leave, -90 ], [ :return, -60 ], [ :retire, -95 ], [ :change_back ], [ :leave, -61 ], [ :leave, -98 ] ],
    [ true, [ :leave, -90 ], [ :return, -60 ], [ :retire, -95 ], [ :leave, -61 ], [ :change_back ], [ :leave, -98 ] ],
    [ false, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :retire, -95 ], [ :change_back ], [ :retire, -92 ], [ :leave, -98 ] ],
    [ :every, [ :leave, -90 ], [ :return, -60 ], [ :leave, -40 ], [ :sync_return, -70 ] ],
    [ false, [ :leave, -90 ], [ :return, -60 ], [ :leave, -40 ], [ :sync_return, -70 ], [ :sync_leave, -65 ] ],
    [ :every, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :return, -61 ] ],
    [ :every, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :return, -60 ] ],
    [ :every, [ :leave, -90 ], [ :return, -80 ], [ :leave, -60 ], [ :return, -40 ], [ :leave, -41 ], [ :leave, -81 ] ],
    [ :every, [ :leave, -90 ], [ :return, -80 ], [ :leave, -60 ], [ :return, -40 ], [ :leave, -41 ], [ :return, -20 ], [ :leave, -21 ], [ :leave, -81 ] ],
    [ false, [ :leave, -40 ], [ :sync_return, -61 ], [ :retire, -97 ], [ :leave, -50 ], [ :leave, -120 ], [ :leave, -61 ] ],
    [ false, [ :leave, -30 ], [ :leave, -40 ], [ :sync_return, -61 ], [ :return, -45 ], [ :leave, -61 ], [ :retire, -92 ], [ :change_back ] ],
    [ false, [ :leave, -40 ], [ :sync_return, -61 ], [ :leave, -30 ], [ :retire, -80 ], [ :leave, -98 ], [ :leave, -60 ] ],
    [ :every, [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :sync_return, -70 ], [ :leave, -40 ] ],
    [ :every, [ :leave, -90 ], [ :return, -60 ], [ :sync_return, -70 ], [ :leave, -61 ] ]
  ].freeze

  should "hold every sequence a fix came with to the same rules" do
    breaks = KNOWN.flat_map { |accepted, *steps| walk(steps, last_accepted: accepted == true, every_step: accepted == :every) }

    assert_empty breaks
  end

  should "cancel a same-day return's leaving and keep the absence before the return it withdrew" do
    [ -61, -60 ].each do |back|
      start_sequence
      assert [ [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :return, back ] ].all? { attempt(it) }

      assert_equal [ [ day(-90), day(-60) ] ], history_absences, "returned #{back}"
    end
  end

  should "lift a retirement's cap to the day before a sync's return that cancelled the leaving, not to that leaving" do
    start_sequence
    [ [ :leave, -90 ], [ :return, -60 ] ].each { assert attempt(it), it.inspect }
    in_tenant do
      OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@person.id, @unit, provider: "espalia", effective_on: day(-50).iso8601, allocation: 1)
      append_leaving_only_older_streams_hold(@person.id, effective_on: day(20).iso8601)
    end
    assert attempt([ :retire, -5 ])
    assert attempt([ :sync_return, 0 ])

    assert attempt([ :change_back, nil ])
    assert_not person.left?
    assert_equal day(-1).iso8601, ends[@unit]
  end

  context "with a sync's return today that cancelled a leaving ahead, while they belong to a unit" do
    setup do
      start_sequence
      [ [ :leave, -90 ], [ :return, -60 ] ].each { assert attempt(it), it.inspect }
      in_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@person.id, @unit, provider: "espalia", effective_on: day(-50).iso8601, allocation: 1)
        append_leaving_only_older_streams_hold(@person.id, effective_on: day(20).iso8601)
      end
      assert attempt([ :sync_return, 0 ])
    end

    should "refuse a leaving before that return, so a change-back can't carry a unit's end to the leaving it cancelled" do
      assert attempt([ :retire, -5 ])

      assert_refused_before_cancelling_return
      assert_not attempt([ :return, -10 ])
      assert attempt([ :change_back, nil ])
      assert_not person.left?
      assert_equal history_absences, person.times_away
    end

    should "refuse a leaving before that return, so a retired unit's end can't outlast the leaving" do
      assert attempt([ :retire, -5 ])

      assert_refused_before_cancelling_return
      assert_equal day(-5).iso8601, ends[@unit]
    end

    should "still refuse a correction before that return once they have left again" do
      assert attempt([ :leave, 0 ])

      error = assert_raises(RuntimeError) { in_tenant { handler.mark_left(@person.id, effective_on: day(-30)) } }
      assert_match(/Their return on #{day(0).iso8601} cancelled the leaving recorded for #{day(20).iso8601}/, error.message)
      assert_equal day(0), person.left_on
      assert_equal [ [ day(-90), day(-60) ] ], history_absences
    end

    should "end their unit on a leaving marked since, not on the leaving the return cancelled" do
      assert_equal day(20).iso8601, ends[@unit]

      assert attempt([ :leave, 0 ])
      assert_equal day(0).iso8601, ends[@unit]
      assert_equal [ [ day(-90), day(-60) ] ], history_absences
    end

    should "refuse a leaving before that return, so no correction brings it back with an absence nobody recorded" do
      assert_refused_before_cancelling_return

      assert attempt([ :leave, 0 ])
      assert_equal day(0), person.left_on
      assert_equal [ [ day(-90), day(-60) ] ], history_absences
      assert_equal history_absences, person.times_away
    end
  end

  should "hold a sync's backdated leaving to the return the sync recorded, their only one, so it withdraws nothing" do
    start_sequence
    in_tenant { append_leaving_only_older_streams_hold(@person.id, effective_on: day(20).iso8601) }
    assert attempt([ :sync_return, 0 ])
    in_tenant do
      OrgGraph::CommandHandler.new(actor: SYSTEM).sync_person(@person.id, provider: "espalia", effective_on: day(0).iso8601,
                                                                          employment_status: "left", left_on: day(-100).iso8601)
    end

    assert_equal day(0), person.left_on
    assert_empty person.instance_variable_get(:@withdrawn)
  end

  should "still refuse a leaving before their start once a sync's return, their only one, cancelled the leaving ahead" do
    start_sequence
    in_tenant { append_leaving_only_older_streams_hold(@person.id, effective_on: day(20).iso8601) }
    assert attempt([ :sync_return, 0 ])

    assert_not attempt([ :leave, -250 ])
    assert_not person.left?
    assert attempt([ :leave, 0 ])
    assert_equal day(0), person.left_on
  end

  context "with a leaving still ahead that a stream written before leavings waited holds" do
    setup do
      start_sequence
      [ [ :leave, -90 ], [ :return, -60 ] ].each { assert attempt(it), it.inspect }
      in_tenant { append_leaving_only_older_streams_hold(@person.id, effective_on: day(20).iso8601) }
    end

    should "let today's sync return cancel it, so the record holds only the absence History does" do
      assert attempt([ :sync_return, 0 ])

      assert_not person.left?
      assert_equal [ [ day(-90), day(-60) ] ], person.times_away
      assert_equal history_absences, person.times_away
      assert_equal day(-90), person.return_followed
      assert_not person.start_correctable?, "History still holds the absence before the return on #{day(-60)}"
    end

    should "date a sync's leaving today on the day it sends, not on the leaving it cancelled" do
      assert attempt([ :sync_return, 0 ])
      held = :unset
      in_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM).sync_person(@person.id, provider: "espalia", effective_on: day(0).iso8601,
                                                                            employment_status: "left", left_on: day(0).iso8601) { held = it }
      end

      assert_nil held
      assert_equal day(0), person.left_on
    end

    should "read the same floors from the stream as main wrote it, with no new write" do
      in_tenant do
        OrgGraph::Repository.new.with_person(@person.id) do |aggregate|
          aggregate.apply(OrgGraph::Events::PersonReturned.new(data: { person_id: @person.id, provider: "espalia", effective_on: day(0).iso8601 }))
        end
      end
      written = person_events.size

      assert_equal [ [ day(-90), day(-60) ] ], person.times_away
      assert_equal written, person_events.size
      assert attempt([ :leave, 0 ])
      assert_equal day(0), person.left_on
    end

    should "refuse to correct today's sync return, as it cancelled the leaving it followed, leaving the start where it stands" do
      assert attempt([ :sync_return, 0 ])
      started = person.recorded_start

      error = assert_raises(RuntimeError) { in_tenant { handler.correct_return(@person.id, effective_on: day(-10), current: day(0)) } }

      assert_match(/cancelled it, so it has no date to correct/, error.message)
      assert_equal [ day(0), started ], [ person.returned_on, person.recorded_start ]
      assert_not in_tenant { handler.correct_return(@person.id, effective_on: day(0), current: day(0)) }.changed
      assert_not in_tenant { person.return_correctable? }
    end
  end

  should "let a sync's return that cancelled a leaving be corrected once that leaving's date has passed, to that date or later" do
    start_sequence
    left, back, now = day(20), day(25), day(30)
    in_tenant { append_leaving_only_older_streams_hold(@person.id, effective_on: left.iso8601) }
    assert attempt([ :sync_return, 0 ])
    returned = day(0)
    travel_to(left) { assert_not in_tenant { person.return_correctable? } }

    travel_to(now) do
      assert in_tenant { person.return_correctable? }
      error = assert_raises(RuntimeError) { in_tenant { handler.correct_return(@person.id, effective_on: left - 1, current: returned) } }
      assert_match(/They left on #{left.iso8601}, the earliest return date/, error.message)

      assert in_tenant { handler.correct_return(@person.id, effective_on: back, current: returned) }.changed
      assert_equal back, person.returned_on
      assert_equal [ [ left, back ] ], person.times_away
      assert_equal history_absences, person.times_away
    end
  end

  # A sync's return today cancels a leaving recorded for day 20, after a
  # leaving on day -90 and a return on -60. Each state is how things stand
  # when the action runs; each cell is the outcome: refused, or when they
  # left and returned, their absences, and the unit's end before -> after.
  CANCELLED_LEAVING_STATES = {
    on_its_day: { today: 20 },
    after_its_day: { today: 30 },
    employed: { today: 0 },
    left_again: { today: 10, leave: 0 },
    capped_before_return: { today: 0, retire: -5 }
  }.freeze

  CANCELLED_LEAVING_CELLS = {
    on_its_day: {
      leave: "left 5, back 0, away [-90..-60], end 20 -> 5", leave_before_return: "refused: cancelled the leaving",
      return: "refused: haven't left", correct_leaving: "refused: no leaving stands",
      correct_return: "refused: has no", correct_return_before_leaving: "refused: has no",
      change_retirement_back: "left 20, back 0, away [-90..-60], end 10 -> 20"
    },
    after_its_day: {
      leave: "left 5, back 0, away [-90..-60], end 20 -> 5", leave_before_return: "refused: cancelled the leaving",
      return: "refused: haven't left", correct_leaving: "refused: no leaving stands",
      correct_return: "left 20, back 25, away [-90..-60, 20..25], end 20 -> 20", correct_return_before_leaving: "refused: the earliest return date",
      change_retirement_back: "left 20, back 0, away [-90..-60], end 10 -> 20"
    },
    employed: {
      leave: "left 0, back 0, away [-90..-60], end 20 -> 0", leave_before_return: "refused: cancelled the leaving",
      return: "refused: haven't left", correct_leaving: "refused: no leaving stands",
      correct_return: "refused: has no", correct_return_before_leaving: "refused: has no",
      change_retirement_back: "left 20, back 0, away [-90..-60], end -2 -> -1"
    },
    left_again: {
      leave: "left 5, back 0, away [-90..-60], end 0 -> 5", leave_before_return: "refused: cancelled the leaving",
      return: "left 0, back 10, away [-90..-60, 0..10], end 0 -> 0", correct_leaving: "left 5, back 0, away [-90..-60], end 0 -> 5",
      correct_return: "refused: no return to correct", correct_return_before_leaving: "refused: no return to correct",
      change_retirement_back: "left 0, back 0, away [-90..-60], end -2 -> 0"
    },
    capped_before_return: {
      leave: "left 0, back 0, away [-90..-60], end -5 -> -5", leave_before_return: "refused: cancelled the leaving",
      return: "refused: haven't left", correct_leaving: "refused: no leaving stands",
      correct_return: "refused: has no", correct_return_before_leaving: "refused: has no",
      change_retirement_back: "left 20, back 0, away [-90..-60], end -5 -> -1"
    }
  }.freeze

  should "hold every cell of a cancelled leaving's table to its outcome and the sweep's rules" do
    differ = CANCELLED_LEAVING_CELLS.flat_map do |state, cells|
      cells.filter_map do |action, expected|
        got, breaks = cancelled_leaving_cell(CANCELLED_LEAVING_STATES.fetch(state), action)
        "#{state} / #{action}: #{got}, not #{expected}#{" (#{breaks.join(", ")})" if breaks.any?}" unless breaks.empty? && got.start_with?(expected)
      end
    end

    assert_empty differ
  end

  should "still refuse a return dated before a leaving that has taken effect" do
    start_sequence
    assert attempt([ :leave, -90 ])

    assert_not attempt([ :return, -95 ])
  end

  should "keep a correction before a withdrawn return's leaving once a later leaving brings the return back" do
    start_sequence
    [ [ :leave, -90 ], [ :return, -60 ], [ :leave, -61 ], [ :leave, -95 ], [ :leave, -30 ] ].each { assert attempt(it), it.inspect }

    assert_equal day(-95).iso8601, ends[@unit]
    assert_equal [ [ day(-95), day(-60) ] ], person.times_away
  end

  should "hand the leaving an end whose retirement is changed back while the return is withdrawn" do
    start_sequence
    [ [ :leave, -90 ], [ :return, -60 ], [ :retire, -95 ], [ :leave, -61 ], [ :change_back ], [ :leave, -98 ] ].each { assert attempt(it), it.inspect }

    assert_equal day(-98).iso8601, ends[@unit]
  end

  should "hand the leaving the end of a unit's later period once a retirement capping both periods is changed back" do
    start_sequence
    [ [ :move, -75 ], [ :move, -45 ], [ :leave, -31 ], [ :return, -20 ], [ :retire, -80 ], [ :change_back ], [ :leave, -21 ],
      [ :leave, -35 ] ].each { assert attempt(it), it.inspect }

    assert_equal day(-35).iso8601, ends[@unit]
  end

  should "hand the leaving a unit's end once a retirement capping both periods, recorded before the return, is changed back" do
    start_sequence
    [ [ :move, -75 ], [ :move, -45 ], [ :leave, -31 ], [ :retire, -80 ], [ :return, -20 ], [ :change_back ], [ :leave, -21 ],
      [ :leave, -35 ] ].each { assert attempt(it), it.inspect }

    assert_equal day(-35).iso8601, ends[@unit]
  end

  should "take a marked return's mark away once the retirement capping an earlier period is changed back" do
    run_steps([ [ :move, -75 ], [ :move, -45 ], [ :leave, -31 ], [ :return, -20 ], [ :retire, -80 ] ])
    marked = person.instance_variable_get(:@return_ends).sole

    assert_equal [ @unit ], marked[:capped].values.uniq
    assert attempt([ :change_back ])
    cleared = person.instance_variable_get(:@return_ends).sole

    assert_empty cleared[:capped]
    assert_not_includes cleared[:touched], @unit
  end

  context "a stream folded before a return the cap never marked was left as it was" do
    setup { fold_as_before }

    teardown { UnmarkedLiftAsBefore.on = false }

    should "keep the unit's end where that fold left it, and move it with the next correction" do
      UnmarkedLiftAsBefore.on = true
      run_steps([ [ :move, -75 ], [ :move, -45 ], [ :leave, -31 ], [ :retire, -80 ], [ :return, -20 ], [ :change_back ], [ :leave, -21 ], [ :leave, -25 ] ])
      UnmarkedLiftAsBefore.on = false

      assert_equal day(-31).iso8601, ends[@unit]
      assert_includes person.instance_variable_get(:@leaving_ends).keys, @unit
      assert attempt([ :leave, -35 ])
      assert_equal day(-35).iso8601, ends[@unit]
    end

    should "be counted apart, left now or returned since, and not once the next correction moved the end" do
      steps = [ [ :move, -75 ], [ :move, -45 ], [ :leave, -31 ], [ :retire, -80 ], [ :return, -20 ], [ :change_back ], [ :leave, -21 ], [ :leave, -25 ] ]
      UnmarkedLiftAsBefore.on = true
      run_steps([ *steps, [ :return, -10 ] ])
      run_steps(steps)
      UnmarkedLiftAsBefore.on = false

      assert_equal({ left: 1, returned: 1 }, ChangedBackLiftCount.counts(@tenant, noted: :changed_back_unmarked))
      assert_equal({ left: 0, returned: 0 }, ChangedBackLiftCount.counts(@tenant))

      assert attempt([ :leave, -35 ])
      run_steps(steps)

      assert_equal({ left: 0, returned: 1 }, ChangedBackLiftCount.counts(@tenant, noted: :changed_back_unmarked))
    end
  end

  should "move a unit's later end with the leaving's correction after a retirement before both periods is changed back" do
    start_sequence
    [ [ :move, -75 ], [ :move, -45 ], [ :leave, -40 ], [ :return, -20 ], [ :retire, -97 ], [ :change_back ], [ :leave, -21 ],
      [ :leave, -35 ] ].each { assert attempt(it), it.inspect }

    assert_equal day(-35).iso8601, ends[@unit]
  end

  should "hand the leaving a unit's end whichever period's lift the fold meets last" do
    start_sequence
    [ [ :move, -75 ], [ :move, -45 ], [ :leave, -31 ], [ :return, -20 ], [ :retire, -80 ], [ :leave, -21 ], [ :change_back ] ].each { assert attempt(it), it.inspect }
    # The events the aggregate wrote, with its two lifts of the unit's caps folded in the other order.
    events = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person.id, tenant: @tenant)).to_a
    lifts = events.each_index.select { events[it].is_a?(OrgGraph::Events::MembershipEndMoved) && events[it].data[:changed_back_id] }

    assert_equal 2, lifts.size
    events[lifts.first], events[lifts.last] = events[lifts.last], events[lifts.first]
    swapped = OrgGraph::PersonAggregate.new.tap { |aggregate| events.each { aggregate.apply(it) } }

    [ person, swapped ].each do |aggregate|
      assert_includes aggregate.instance_variable_get(:@leaving_ends).keys, @unit
      assert_nil aggregate.send(:withdrawn_floor)
    end
  end

  context "the count of people whose streams hold an earlier period's lift" do
    should "count apart a person who returned after a correction that left the unit's end behind" do
      EarlierLiftAsBefore.on = true
      run_steps([ [ :move, -75 ], [ :move, -45 ], [ :leave, -40 ], [ :return, -20 ], [ :retire, -97 ], [ :change_back ], [ :leave, -21 ], [ :leave, -35 ], [ :return, -10 ] ])

      assert_equal({ left: 0, returned: 1 }, ChangedBackLiftCount.counts(@tenant))
    end

    setup { fold_as_before }

    teardown { EarlierLiftAsBefore.on = false }

    should "count a correction that left the unit's end behind, and no stream written since" do
      tails = [ [ [ :leave, -31 ], [ :retire, -80 ] ], [ [ :leave, -40 ], [ :retire, -97 ] ] ]
      sequence = ->((leave, retire)) { [ [ :move, -75 ], [ :move, -45 ], leave, [ :return, -20 ], retire, [ :change_back ], [ :leave, -21 ] ] }
      EarlierLiftAsBefore.on = true
      tails.each { run_steps(sequence.(it)) }
      attempt([ :leave, -35 ])
      withdrawn_first = [ [ :move, -75 ], [ :move, -45 ], [ :leave, -40 ], [ :return, -20 ], [ :retire, -97 ], [ :leave, -21 ], [ :change_back ], [ :leave, -35 ] ]
      run_steps(withdrawn_first)

      assert_equal({ left: 2, returned: 0 }, ChangedBackLiftCount.counts(@tenant))

      EarlierLiftAsBefore.on = false
      tails.each { run_steps([ *sequence.(it), [ :leave, -35 ] ]) }
      run_steps(withdrawn_first)

      assert_equal({ left: 2, returned: 0 }, ChangedBackLiftCount.counts(@tenant))
    end
  end

  should "keep the ends a withdrawn return gave back, and its floor, as the return cleared them" do
    random = Random.new(SEED)
    breaks = Array.new(SEQUENCES) { walk(Array.new(LENGTH) { draw(random) }) }.flatten

    assert_empty breaks.first(5), "seed #{SEED}"
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def day(offset) = Date.current + offset

  def handler = OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person))

  def structure = OrgGraph::StructureCommandHandler.new(actor: SYSTEM)

  # Runs each step, holding each one accepted to the rules.
  #
  # @return [Array<String>] each rule the sequence broke, with the steps so far
  def walk(steps, last_accepted: false, every_step: false)
    start_sequence
    taken = []
    steps.each_with_index.flat_map do |step, at|
      before = observe
      accepted = attempt(step)
      taken << step
      next [ "refused: #{taken.inspect}" ] if !accepted && (every_step || (last_accepted && at == steps.size - 1))
      next [] unless accepted

      after = observe
      judged = [ SYNC_STEPS.fetch(step.first, step.first), *(step.first == :sync_leave && @leaving_held ? [ (@leaving_held - Date.current).to_i ] : step.drop(1)) ]
      [ *rerun_breaks(after), *check(before, after, judged) ].map { "#{it}: #{taken.inspect}" }.tap { note(before, after, judged) }
    end
  rescue StandardError => e
    [ "#{e.class}: #{e.message} at #{e.backtrace.grep(/sequences_test|contexts\/org_graph/).first}: #{taken.inspect}" ]
  end

  def start_sequence
    in_tenant do
      @person = create(:person, tenant: @tenant)
      @unit, @other = Array.new(2) { SecureRandom.uuid_v7 }
      level = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))
                   .of_type(OrgGraph::Events::TaxonomyDefined).first.data[:levels].second[:level_id]
      [ @unit, @other ].each do |unit|
        structure.create_unit(unit, "Unit #{unit.last(4)}", level_id: level, parent_id: @org[:engineering], effective_on: day(-300).iso8601)
      end
      OrgGraph::CommandHandler.new(actor: SYSTEM).sync_person(@person.id, provider: "espalia", effective_on: day(-200).iso8601,
                                                                          employment_status: "employed", started_on: day(-200).iso8601)
      OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@person.id, @unit, provider: "espalia", effective_on: day(-200).iso8601, allocation: 1)
    end
    @retirement = nil
    @cleared = {}
    @changed_since = {}
    @corrected = {}
    @withdrew = {}
  end

  def draw(random)
    case random.rand(12)
    when 0..3 then [ :leave, LEAVINGS.sample(random:) ]
    when 4..5 then [ :return, RETURNS.sample(random:) ]
    when 6..7 then [ :retire, RETIREMENTS.sample(random:) ]
    when 8 then [ :change_back ]
    when 9 then [ :move, MOVES.sample(random:) ]
    when 10 then [ :sync_return, SYNC_RETURNS.sample(random:) ]
    else [ :sync_leave, SYNC_LEAVINGS.sample(random:) ]
    end
  end

  # @return [Boolean] whether the command was accepted
  def assert_refused_before_cancelling_return
    error = assert_raises(RuntimeError) { in_tenant { handler.mark_left(@person.id, effective_on: day(-30)) } }

    assert_match(/Their return on #{day(0).iso8601} cancelled the leaving recorded for #{day(20).iso8601}, so the earliest leaving date is #{day(0).iso8601}/,
                 error.message)
    assert_not person.left?
  end

  # @return [Array(String, Array<String>)] the cell's outcome, and the sweep's rules it broke
  def cancelled_leaving_cell(state, action)
    base = Date.current
    travel_to(base) do
      start_sequence
      [ [ :leave, -90 ], [ :return, -60 ] ].each { assert attempt(it) }
      in_tenant do
        OrgGraph::CommandHandler.new(actor: SYSTEM).set_membership(@person.id, @unit, provider: "espalia", effective_on: day(-50).iso8601, allocation: 1)
        append_leaving_only_older_streams_hold(@person.id, effective_on: day(20).iso8601)
      end
      assert attempt([ :retire, state[:retire] ]) if state[:retire]
      assert attempt([ :sync_return, 0 ])
      assert attempt([ :leave, state[:leave] ]) if state[:leave]
    end
    travel_to(base + state[:today]) do
      on = ->(offset) { base + offset }
      unless action != :change_retirement_back || state[:retire]
        in_tenant { structure.retire_unit(@unit, effective_on: on.(state.key?(:leave) || state[:today].zero? ? -2 : 10).iso8601) }
        @retirement = [ structure_events.of_type(OrgGraph::Events::UnitRetired).last.event_id, nil ]
      end
      was = ends[@unit]
      outcome = begin
        in_tenant do
          case action
          when :leave then handler.mark_left(@person.id, effective_on: on.(state[:today].zero? ? 0 : 5))
          when :leave_before_return then handler.mark_left(@person.id, effective_on: on.(-30))
          when :return then handler.mark_returned(@person.id, effective_on: on.(state[:today]))
          when :correct_leaving then state[:leave] ? handler.mark_left(@person.id, effective_on: on.(5)) : raise("no leaving stands")
          when :correct_return then handler.correct_return(@person.id, effective_on: on.(state[:today].zero? ? -1 : [ state[:today], 25 ].min), current: on.(0))
          when :correct_return_before_leaving then handler.correct_return(@person.id, effective_on: on.(19), current: on.(0))
          when :change_retirement_back then attempt([ :change_back ]) || raise("refused")
          end
        end
        nil
      rescue RuntimeError => e
        "refused: #{e.message}"
      end
      after = observe
      rel = ->(date) { (Date.iso8601(date.to_s) - base).to_i }
      away = after[:aggregate].times_away.map { |left, back| "#{rel.(left)}..#{rel.(back)}" }.join(", ")
      outcome ||= "left #{rel.(after[:aggregate].left_on)}, back #{rel.(after[:aggregate].returned_on)}, away [#{away}], end #{rel.(was)} -> #{rel.(ends[@unit])}"
      outcome = outcome.sub(/\Arefused: .*?(cancelled the leaving|haven't left|no leaving stands|has no|the earliest return date|no return to correct).*\z/m, 'refused: \\1')
      breaks = [ *rerun_breaks(after), ("an end past its unit's retirement" if past_retirement?(after)), ("an end inside an absence" if end_while_away?(after)),
                 *parity_breaks(after), ("History's absences differ" unless history_absences == after[:aggregate].times_away) ].compact
      [ outcome, breaks ]
    end
  end

  def attempt((name, offset))
    in_tenant do
      case name
      when :leave then handler.mark_left(@person.id, effective_on: day(offset))
      when :return then handler.mark_returned(@person.id, effective_on: day(offset))
      when :sync_return
        OrgGraph::CommandHandler.new(actor: SYSTEM).sync_person(@person.id, provider: "espalia", effective_on: day(offset).iso8601,
                                                                            employment_status: "employed")
      when :sync_leave
        # A sync runs today, and no leaving or return is dated after it.
        next false if person.status_changed_on&.>(day(offset + 1))

        @leaving_held = nil
        OrgGraph::CommandHandler.new(actor: SYSTEM).sync_person(@person.id, provider: "espalia", effective_on: day(offset + 1).iso8601,
                                                                            employment_status: "left", left_on: day(offset).iso8601) { @leaving_held = it }
      when :retire
        structure.retire_unit(@unit, effective_on: day(offset).iso8601)
        @retirement = [ structure_events.of_type(OrgGraph::Events::UnitRetired).last.event_id, day(offset).iso8601 ]
      when :change_back
        next false unless @retirement

        entry = OrgUnitActivity.for_unit(@unit).find_by!(event_type: "UnitRetired", event_id: @retirement.first)
        OrgGraph::ChangeBackHandler.new(actor: SYSTEM).change_back_group(entry.cause_id)
        @retirement = nil
      when :move
        from, to = person.instance_variable_get(:@memberships).key?(@unit) ? [ @unit, @other ] : [ @other, @unit ]
        OrgGraph::CommandHandler.new(actor: SYSTEM).move_membership(@person.id, from, to, effective_on: day(offset).iso8601)
      end
      true
    end
  rescue RuntimeError => e
    warn "refused #{name}: #{e.message}" if ENV["ORG_GRAPH_SEQUENCE_REFUSALS"]
    false
  end

  # Writes as the aggregate did before an earlier period's lift was told apart,
  # so a test can hold streams written then.
  module EarlierLiftAsBefore
    mattr_accessor :on, default: false

    private

    def lift_capped(unit_id, cap_id, lifted_on, lifted) = super(unit_id, cap_id, lifted_on, (lifted unless EarlierLiftAsBefore.on))
  end

  # Folds a retirement cap's change back as the aggregate did before a return
  # the cap never marked was left as it was, so a test can hold streams written then.
  module UnmarkedLiftAsBefore
    mattr_accessor :on, default: false

    private

    def lift_capped(unit_id, cap_id, lifted_on, lifted)
      return super unless UnmarkedLiftAsBefore.on

      earlier = lifted && lifted[:entered_by] != @periods.fetch(unit_id, []).last&.fetch(:entered_by, nil)
      [ *@returns.zip(@return_ends), *@withdrawn ].each do |pair, cleared, restored|
        held = cleared[:ends][unit_id]
        back = cleared[:capped]&.key?(cap_id) && (earlier || (held && lifted_on == cleared_end_on(pair, held)))
        next cleared[:touched] << unit_id unless back
        next unless cleared[:capped]&.delete(cap_id) && held && restored && marked_units(cleared).exclude?(unit_id)

        @leaving_ends[unit_id] = held
        @held_ends |= [ unit_id ]
        restored << unit_id
      end
    end
  end

  # The count's watch goes on last, so it sees each lift whichever fold runs below it.
  def fold_as_before
    require Rails.root.join("script/org_graph/changed_back_lift_count").to_s
    [ UnmarkedLiftAsBefore, EarlierLiftAsBefore, ChangedBackLiftCount::Watch ].each do |fold|
      OrgGraph::PersonAggregate.prepend(fold) unless OrgGraph::PersonAggregate <= fold
    end
  end

  # Runs each step, every one of which must be accepted, in a fresh sequence.
  def run_steps(steps)
    start_sequence
    steps.each { assert attempt(it), it.inspect }
  end

  def structure_events = Rails.configuration.event_store.read.stream(EventStreamNaming.org_structure_stream(tenant: @tenant))

  def person = in_tenant { OrgGraph::Repository.new.load_person(@person.id) }

  def ends = person.instance_variable_get(:@membership_ends)

  def observe
    aggregate = person
    { aggregate:, returns: aggregate.instance_variable_get(:@returns).map(&:first), floor: aggregate.send(:withdrawn_floor),
      withdrawn: aggregate.instance_variable_get(:@withdrawn).map(&:first), ends: aggregate.instance_variable_get(:@membership_ends).dup,
      leaving_ends: aggregate.instance_variable_get(:@leaving_ends).keys }
  end

  # What each return cleared, by its date, and the units changed since by
  # anything but a leaving. A replacement keeps what the return it replaced
  # cleared. A leaving while a return is withdrawn dates the absence that
  # ends at the earliest one, when it goes before the leaving that return followed.
  def note(before, after, (name, on))
    @changed_since.each_value { it << @unit } if %i[retire change_back move].include?(name)
    (after[:withdrawn] - before[:withdrawn]).each do |back, followed|
      @withdrew[day(on)] = [ followed.to_date, back.to_date ] if name == :leave && followed&.to_date&.<(day(on))
    end
    if name == :leave && (earliest = after[:withdrawn].last)
      @corrected[earliest.first] = (day(on) if day(on) < earliest.last.to_date)
    end
    return unless name == :return

    new_on = after[:returns].last
    if before[:aggregate].instance_variable_get(:@last_status_change)&.first == OrgGraph::Events::PersonReturned
      replaced = before[:returns].last
      @cleared[new_on], @changed_since[new_on] = @cleared.delete(replaced), @changed_since.delete(replaced)
    else
      @cleared[new_on] = before[:leaving_ends].to_h { [ it, before[:ends][it] ] }
      @changed_since[new_on] = Set.new
    end
  end

  def check(before, after, (name, on))
    breaks = []
    breaks << "a return after the leaving stands" if name == :leave && after[:returns].any? { it.to_date > day(on) }
    breaks << "an end past its unit's retirement" if past_retirement?(after)
    breaks << "an end inside an absence a return ends" if end_while_away?(after)
    breaks << "History drops or keeps other returns" unless history_returns == after[:returns]
    breaks << "an absence that ends before it starts" if after[:aggregate].times_away.any? { |left, back| back < left }
    breaks.concat(parity_breaks(after))
    if name == :leave && before[:withdrawn] == after[:withdrawn] && before[:floor] && after[:floor].to_s > before[:floor].to_s
      breaks << "the floor rose on a leaving"
    end
    restored = after[:returns].last if name == :leave && after[:returns].last.to_s > before[:returns].last.to_s
    return breaks unless restored

    if (corrected = @corrected.delete(restored))
      followed = after[:aggregate].instance_variable_get(:@returns).last.last.to_date
      breaks << "a correction to #{corrected} undone: the return follows #{followed}" unless followed == corrected
      breaks << "a correction's ends undone: #{after[:ends]}, not #{before[:ends]}" unless after[:ends] == before[:ends]
      return breaks
    end
    (@cleared[restored] || {}).each do |unit, stood|
      next if @changed_since[restored].include?(unit)

      breaks << "a restored end at #{after[:ends][unit]}, not #{stood}" unless after[:ends][unit] == stood
    end
    breaks
  end

  # Running the leaving's ends again, as a retried job would, from the stream
  # alone, writes nothing: what the last run forgot without an event, it
  # forgets again.
  def rerun_breaks(after)
    return [] unless after[:aggregate].left?

    written = person_events.size
    in_tenant { OrgGraph::CommandHandler.new(actor: SYSTEM).end_memberships(@person.id, effective_on: after[:aggregate].left_on) }
    person_events.size == written ? [] : [ "ending the memberships again wrote #{person_events.drop(written).map { it.class.name.demodulize }}" ]
  end

  def person_events = in_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person.id)).to_a }

  def past_retirement?(after)
    return false unless @retirement

    after[:aggregate].instance_variable_get(:@periods).fetch(@unit, []).any? do |period|
      period[:last] && period[:last].to_s > [ @retirement.last, period[:changed_on].to_s ].max
    end
  end

  # A membership a return's leaving ended, its unit's last, can't run on after
  # the leaving that return follows, unless it last changed after that leaving
  # or its unit changed since the return cleared it.
  def end_while_away?(after)
    periods = after[:aggregate].instance_variable_get(:@periods)
    after[:aggregate].instance_variable_get(:@returns).any? do |back, left|
      next false unless left

      (@cleared[back] || {}).each_key.any? do |unit|
        next false if @changed_since[back]&.include?(unit)

        period = periods.fetch(unit, []).last
        period&.dig(:last) && period[:changed_on].to_s <= left.to_s && period[:last].to_s > left.to_s && period[:last].to_s < back.to_s
      end
    end
  end

  # The record and History agree on every absence but one class: after a
  # leaving withdraws a return, History dates the absence from the leaving
  # before it, where the record pairs the later return with the withdrawing
  # one. A return that cancels the withdrawing leaving ends that absence, in
  # History, on the return it withdrew.
  def parity_breaks(after)
    history = history_absences
    record = record_absences(after)
    history == record ? [] : [ "History's absences #{history}, the record's #{record}" ]
  end

  # A return on its leaving's day or the next cancels it, so neither side holds an absence for it.
  def record_absences(after)
    after[:aggregate].times_away.filter_map do |left, back|
      cancels = back <= left + 1
      next [ left, back ] unless (earlier, withdrawn = @withdrew[left])

      [ (@withdrew.key?(earlier) ? left_before_withdrawals(earlier) : earlier), cancels ? withdrawn : back ]
    end.reject { |left, back| back <= left + 1 }
  end

  def left_before_withdrawals(left) = @withdrew.key?(left) ? left_before_withdrawals(@withdrew[left].first) : left

  def history_absences
    points = in_tenant { OrgGraph::Projections::History.new.send(:status_points, person_events) }
    points.each_with_index.filter_map do |point, at|
      next unless point.value&.fetch("employment_status", nil) == "left"

      back = points[(at + 1)..].find { it.value&.fetch("employment_status", nil) == "employed" }
      [ point.from - 1, back.from ] if back
    end
  end

  def history_returns
    OrgGraph::Projections::History.standing(person_events).grep(OrgGraph::Events::PersonReturned).map { it.data[:effective_on] }
  end
end
