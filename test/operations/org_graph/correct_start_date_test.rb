# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::CorrectStartDateTest < ActiveSupport::TestCase
  include OrgGraphFixture

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    in_tenant do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant))
      @editor = create(:tenant_user, tenant: @tenant, org_graph_editor: true, person: create(:person, tenant: @tenant))
      @ada = create(:person, tenant: @tenant)
      system_handler.record_person(@ada.id, provider: "espalia", effective_on: "2025-06-01", employment_status: "employed",
                                            started_on: "2025-06-01")
    end
  end

  should "correct the start date" do
    assert_equal({ person_id: @ada.id, started_on: "2025-05-01", changed: true }, correct("2025-05-01"))
    assert_equal Date.new(2025, 5, 1), aggregate.started_on
  end

  should "let an Org Graph editor correct a start date, and change nothing for the date already held" do
    assert correct("2025-05-01", as: @editor)[:changed]
    assert_equal({ started_on: "2025-05-01", changed: false }, correct("2025-05-01").slice(:started_on, :changed))
  end

  should "refuse a start after today for someone who has started" do
    assert_refused "A start date can't be after today, #{@tenant.today.iso8601}, for someone who has started",
                   (@tenant.today + 1).iso8601
  end

  should "refuse a correction made from a start date that has changed since" do
    correct("2025-05-01")

    error = assert_raises(Operations::Base::ParameterError) do
      call(Operations::OrgGraph::CorrectStartDate, { person_id: @ada.id, started_on: "2025-04-01", current_started_on: "2025-06-01" })
    end
    assert_equal "Their start date is now 2025-05-01; read it again before correcting it", error.message
    assert_equal Date.new(2025, 5, 1), aggregate.started_on
  end

  should "refuse a date that isn't one" do
    assert_raises(Operations::Base::ParameterError, match: /started_on must be a date/) { correct("soon") }
  end

  should "refuse a start after the day they left" do
    call(Operations::OrgGraph::RecordLeaving, { person_id: @ada.id, effective_on: "2026-03-01" })

    assert_refused "They left on 2026-03-01, so their start date can't be after it", "2026-03-10"
    assert correct("2026-02-01")[:changed]
  end

  should "refuse a hire who left before starting" do
    hire = in_tenant do
      create(:person, tenant: @tenant).tap do |person|
        system_handler.record_person(person.id, provider: "espalia", effective_on: "2026-01-01", employment_status: "pending",
                                                started_on: (@tenant.today + 30).iso8601)
        system_handler.leave(person.id, provider: "espalia", effective_on: "2026-01-02")
      end
    end

    error = assert_raises(Operations::Base::ParameterError) do
      call(Operations::OrgGraph::CorrectStartDate, { person_id: hire.id, started_on: "2026-01-05", current_started_on: "" })
    end
    assert_equal "They left before starting; record them again as a hire", error.message
  end

  context "back at work on a return nobody corrected" do
    setup do
      call(Operations::OrgGraph::RecordLeaving, { person_id: @ada.id, effective_on: "2026-04-30" })
      call(Operations::OrgGraph::RecordReturn, { person_id: @ada.id, effective_on: "2026-06-01" })
    end

    should "refuse a start during their time away, or after their return" do
      %w[2026-05-15 2026-06-10].each do |on|
        assert_refused "They left on 2026-04-30, so their start date can't be after it; to move the day they came back, correct the return", on
      end
    end

    should "correct a start on or before the leaving" do
      assert correct("2026-04-30")[:changed]
      assert correct("2025-03-01")[:changed]
    end
  end

  context "back at work after two times away" do
    setup do
      call(Operations::OrgGraph::RecordLeaving, { person_id: @ada.id, effective_on: "2025-09-30" })
      call(Operations::OrgGraph::RecordReturn, { person_id: @ada.id, effective_on: "2025-12-01" })
      call(Operations::OrgGraph::RecordLeaving, { person_id: @ada.id, effective_on: "2026-04-30" })
      call(Operations::OrgGraph::RecordReturn, { person_id: @ada.id, effective_on: "2026-06-01" })
    end

    should "refuse a start in the earlier time away" do
      assert_refused "They were away from 2025-09-30 to 2025-12-01, so their start date can't fall in that time", "2025-10-15"
    end

    should "correct a start between the two times away" do
      assert correct("2025-12-01")[:changed]
      assert correct("2026-02-01")[:changed]
    end
  end

  context "once a corrected return stands" do
    setup do
      call(Operations::OrgGraph::RecordLeaving, { person_id: @ada.id, effective_on: "2026-04-30" })
      call(Operations::OrgGraph::RecordReturn, { person_id: @ada.id, effective_on: "2026-06-01" })
      call(Operations::OrgGraph::CorrectReturn, { person_id: @ada.id, effective_on: "2026-06-05", current_returned_on: "2026-06-01" })
    end

    should "refuse a start before their time away" do
      assert_refused "Can't change the start date to 2026-04-01: it comes before their time away from 2026-05-01", "2026-04-01"
    end

    should "refuse a start after the leaving their return followed" do
      assert_refused "They left on 2026-04-30, so their start date can't be after it; to move the day they came back, correct the return",
                     "2026-06-20"
    end
  end

  should "refuse a start that would put a fact recorded under a corrected return before employment" do
    correct("2026-01-01")
    call(Operations::OrgGraph::RecordLeaving, { person_id: @ada.id, effective_on: "2026-02-01" })
    call(Operations::OrgGraph::RecordReturn, { person_id: @ada.id, effective_on: "2026-03-01" })
    in_tenant { system_handler.set_membership(@ada.id, @org[:payments], provider: "espalia", effective_on: "2026-01-15", allocation: 1.0) }
    call(Operations::OrgGraph::CorrectReturn, { person_id: @ada.id, effective_on: "2026-02-01", current_returned_on: "2026-03-01" })

    assert_refused "Can't change the start date to 2026-01-20: a membership on 2026-01-15 was recorded under the return", "2026-01-20"
  end

  should "refuse changing your own start date" do
    in_tenant { @admin.update!(person: @ada) }

    assert_refused "You can't change your own start date", "2025-05-01"
  end

  should "refuse someone with neither the admin nor the editor right" do
    stranger = in_tenant { create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant)) }

    assert_raises(Pundit::NotAuthorizedError) { correct("2025-05-01", as: stranger) }
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def system_handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  def aggregate = in_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def call(operation, params, as: @admin) = in_tenant { operation.call(context: context_for(as), params:) }

  def correct(on, as: @admin) = call(Operations::OrgGraph::CorrectStartDate, { person_id: @ada.id, started_on: on, current_started_on: held_start }, as:)

  def held_start = aggregate.started_on&.iso8601.to_s

  def assert_refused(words, on)
    error = assert_raises(Operations::Base::ParameterError) { correct(on) }
    assert_equal words, error.message
  end
end
