# frozen_string_literal: true

require "test_helper"
require "minitest/mock"

class OrgGraph::MembershipFoldTest < ActiveSupport::TestCase
  setup do
    @person_id = SecureRandom.uuid_v7
    @unit_id = SecureRandom.uuid_v7
  end

  should "withdraw a restored end with its chain from the events it folds alone" do
    ended = event(OrgGraph::Events::MembershipEnded, "2026-02-01")
    put_back = event(OrgGraph::Events::MembershipSet, "2026-02-03", changed_back_id: ended.event_id)
    restored = event(OrgGraph::Events::MembershipEnded, "2026-02-05", changed_back_id: put_back.event_id)
    withdrawing = event(OrgGraph::Events::MembershipSet, "2026-02-01", changed_back_id: ended.event_id)
    fold = OrgGraph::MembershipFold.new

    Rails.configuration.event_store.stub(:read, -> { raise "the fold read the event store" }) do
      [ event(OrgGraph::Events::MembershipSet, "2026-01-01"), ended, put_back, restored, withdrawing ].each { fold.apply(it) }
    end

    assert_equal "2026-01-01", fold.memberships.dig(@unit_id, :since)
    assert_empty fold.ends
  end

  should "withdraw a change back that changed nothing, from the events it folds alone" do
    changed = event(OrgGraph::Events::MembershipSet, "2026-01-10", role: "lead")
    withdrawing = event(OrgGraph::Events::MembershipSet, "2026-01-10", role: "member", changed_back_id: changed.event_id)
    redone = event(OrgGraph::Events::MembershipSet, "2026-01-10", role: "lead", changed_back_id: withdrawing.event_id)
    fold = OrgGraph::MembershipFold.new

    Rails.configuration.event_store.stub(:read, -> { raise "the fold read the event store" }) do
      [ event(OrgGraph::Events::MembershipSet, "2026-01-01", role: "member"), changed, withdrawing, redone ].each { fold.apply(it) }
    end

    assert_equal "lead", fold.memberships.dig(@unit_id, :role)
  end

  should "bring back a part restored on a later day once its withdrawal is withdrawn" do
    added = event(OrgGraph::Events::MembershipSet, "2026-02-01")
    taken = event(OrgGraph::Events::MembershipEnded, "2026-02-01", changed_back_id: added.event_id)
    restored = event(OrgGraph::Events::MembershipSet, "2026-03-01", changed_back_id: taken.event_id)
    withdrawal = event(OrgGraph::Events::MembershipEnded, "2026-02-01", changed_back_id: added.event_id)
    withdrawn = event(OrgGraph::Events::MembershipSet, "2026-02-01", changed_back_id: withdrawal.event_id)
    fold = OrgGraph::MembershipFold.new

    Rails.configuration.event_store.stub(:read, -> { raise "the fold read the event store" }) do
      [ added, taken, restored, withdrawal ].each { fold.apply(it) }
      assert_nil fold.memberships[@unit_id]
      assert_equal "2026-03-01", fold.after_change_back(withdrawal.event_id, "2026-02-01").memberships.dig(@unit_id, :since)

      fold.apply(withdrawn)
    end

    assert_equal "2026-03-01", fold.memberships.dig(@unit_id, :since)
  end

  should "move the end an end move names by a withdrawal of a withdrawal, at any depth" do
    added = event(OrgGraph::Events::MembershipSet, "2026-02-01")
    taken = event(OrgGraph::Events::MembershipEnded, "2026-02-01", changed_back_id: added.event_id)
    brought_back = event(OrgGraph::Events::MembershipSet, "2026-02-01", changed_back_id: taken.event_id)
    taken_again = event(OrgGraph::Events::MembershipEnded, "2026-02-01", changed_back_id: brought_back.event_id)
    brought_back_again = event(OrgGraph::Events::MembershipSet, "2026-02-01", changed_back_id: taken_again.event_id)
    removed = event(OrgGraph::Events::MembershipEnded, "2026-02-05", changed_back_id: added.event_id)
    restored = event(OrgGraph::Events::MembershipSet, "2026-02-07", changed_back_id: removed.event_id)
    restored_later = event(OrgGraph::Events::MembershipSet, "2026-03-01", changed_back_id: taken.event_id)
    withdrawal = event(OrgGraph::Events::MembershipEnded, "2026-02-01", changed_back_id: added.event_id)
    withdrawn = event(OrgGraph::Events::MembershipSet, "2026-02-01", changed_back_id: withdrawal.event_id)

    {
      "one step" => [ [ added, taken, brought_back ], brought_back ],
      "two steps" => [ [ added, taken, brought_back, taken_again, brought_back_again ], brought_back_again ],
      "restored on a later day before the withdrawal" => [ [ added, removed, restored, withdrawal, withdrawn ], withdrawn ],
      "withdrawn change restored on a later day" => [ [ added, taken, restored_later, withdrawal, withdrawn ], withdrawn ]
    }.each do |shape, (chain, named)|
      ended = event(OrgGraph::Events::MembershipEnded, "2026-04-01")
      moved = event(OrgGraph::Events::MembershipEndMoved, "2026-04-15", was_on: "2026-04-01", period_entered_by: named.event_id)
      fold = OrgGraph::MembershipFold.new

      Rails.configuration.event_store.stub(:read, -> { raise "the fold read the event store" }) do
        [ *chain, ended, moved ].each { fold.apply(it) }
      end

      assert_equal "2026-04-15", fold.ends[@unit_id], shape
      assert_equal "2026-04-15", fold.periods[@unit_id].last[:last], shape
      assert_equal 1, fold.periods[@unit_id].count { it[:last] == "2026-04-15" }, shape
    end
  end

  should "move the period a withdrawal of a withdrawal brought back, when an older end move named that withdrawal" do
    entered = event(OrgGraph::Events::MembershipSet, "2026-07-10")
    taken = event(OrgGraph::Events::MembershipEnded, "2026-07-10", changed_back_id: entered.event_id)
    brought_back = event(OrgGraph::Events::MembershipSet, "2026-07-10", changed_back_id: taken.event_id)
    first = event(OrgGraph::Events::MembershipSet, "2026-02-01")
    chain = [ first, event(OrgGraph::Events::MembershipEnded, "2026-07-10"), entered, taken, brought_back,
              event(OrgGraph::Events::MembershipEnded, "2026-07-10") ]
    moved = event(OrgGraph::Events::MembershipEndMoved, "2026-07-20", was_on: "2026-07-10", period_entered_by: brought_back.event_id)
    fold = OrgGraph::MembershipFold.new

    Rails.configuration.event_store.stub(:read, -> { raise "the fold read the event store" }) do
      [ *chain, moved ].each { fold.apply(it) }
    end

    assert_equal [ [ first.event_id, "2026-07-10" ], [ entered.event_id, "2026-07-20" ] ],
                 fold.periods[@unit_id].map { it.values_at(:entered_by, :last) }
    assert_equal "2026-07-20", fold.ends[@unit_id]
  end

  should "lift the period a cap naming a withdrawal of a withdrawal moved, whatever period the lift names" do
    first, chain, brought_back = periods_brought_back_on_one_day
    entered = chain[2]
    cap = event(OrgGraph::Events::MembershipEndMoved, "2026-07-05", was_on: "2026-07-10", period_entered_by: brought_back.event_id)
    lift = event(OrgGraph::Events::MembershipEndMoved, "2026-07-10", was_on: "2026-07-05", period_entered_by: first.event_id,
                                                                     changed_back_id: cap.event_id)
    fold = OrgGraph::MembershipFold.new

    Rails.configuration.event_store.stub(:read, -> { raise "the fold read the event store" }) do
      [ *chain, cap, lift ].each { fold.apply(it) }
    end

    assert_equal [ [ first.event_id, "2026-07-10" ], [ entered.event_id, "2026-07-10" ] ],
                 fold.periods[@unit_id].map { it.values_at(:entered_by, :last) }
  end

  should "move no period for an end move naming a withdrawal of a withdrawal once that is withdrawn" do
    first, chain, brought_back = periods_brought_back_on_one_day
    moved = event(OrgGraph::Events::MembershipEndMoved, "2026-07-20", was_on: "2026-07-10", period_entered_by: brought_back.event_id)
    withdrawing = event(OrgGraph::Events::MembershipEnded, "2026-07-10", changed_back_id: brought_back.event_id)
    fold = OrgGraph::MembershipFold.new

    Rails.configuration.event_store.stub(:read, -> { raise "the fold read the event store" }) do
      [ *chain, moved, withdrawing ].each { fold.apply(it) }
    end

    assert_equal [ [ first.event_id, "2026-07-10" ] ], fold.periods[@unit_id].map { it.values_at(:entered_by, :last) }
  end

  private

  def periods_brought_back_on_one_day
    first = event(OrgGraph::Events::MembershipSet, "2026-02-01")
    entered = event(OrgGraph::Events::MembershipSet, "2026-07-10")
    taken = event(OrgGraph::Events::MembershipEnded, "2026-07-10", changed_back_id: entered.event_id)
    brought_back = event(OrgGraph::Events::MembershipSet, "2026-07-10", changed_back_id: taken.event_id)
    [ first, [ first, event(OrgGraph::Events::MembershipEnded, "2026-07-10"), entered, taken, brought_back,
               event(OrgGraph::Events::MembershipEnded, "2026-07-10") ], brought_back ]
  end

  def event(type, effective_on, **data)
    type.new(data: { person_id: @person_id, unit_id: @unit_id, provider: "espalia", effective_on: effective_on, **data })
  end
end
