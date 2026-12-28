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

  private

  def event(type, effective_on, **data)
    type.new(data: { person_id: @person_id, unit_id: @unit_id, provider: "espalia", effective_on: effective_on, **data })
  end
end
