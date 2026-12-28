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
    assert_equal Date.new(2025, 5, 1), aggregate.recorded_start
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
    assert_equal Date.new(2025, 5, 1), aggregate.recorded_start
  end

  should "refuse a date that isn't one" do
    assert_raises(Operations::Base::ParameterError, match: /started_on must be a date/) { correct("soon") }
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

  should "correct only a start History then reads as the start" do
    shapes = {
      "someone at work with a start held" => [ @ada, "2025-05-01" ],
      "someone at work with no start held" => [ recorded("employed"), "2025-05-01" ],
      "a hire yet to start" => [ recorded("pending", started_on: (@tenant.today + 30).iso8601), (@tenant.today + 20).iso8601 ]
    }
    shapes.each do |shape, (person, on)|
      assert correct(on, person:)[:changed], shape
      in_tenant { system_handler.join(person.id, provider: "espalia", effective_on: on) } if shape.include?("hire")

      assert_equal [ Date.iso8601(on), "employed" ], employment(person).last, shape
      assert_equal Date.iso8601(on), aggregate(person).recorded_start, shape
    end
  end

  should "refuse a later start over a fact recorded under the current one, and allow one up to that fact" do
    in_tenant { system_handler.change_title(@ada.id, "Lead", provider: "espalia", effective_on: "2025-07-01") }

    assert_refused "Can't change the start date to 2025-08-01: a title change on 2025-07-01 was recorded under the current start",
                   "2025-08-01"
    assert_equal Date.new(2025, 6, 1), aggregate.recorded_start
    assert correct("2025-07-01")[:changed]
  end

  should "refuse a later start over a fact they were recorded with" do
    lead = in_tenant do
      create(:person, tenant: @tenant).tap do |person|
        system_handler.record_person(person.id, provider: "espalia", effective_on: "2025-07-01", employment_status: "employed",
                                                started_on: "2025-06-01", title: "Lead")
      end
    end

    error = assert_raises(Operations::Base::ParameterError) { correct("2025-08-01", person: lead) }
    assert_equal "Can't change the start date to 2025-08-01: a title on 2025-07-01 was recorded under the current start", error.message
  end

  should "move a hire's start past the facts recorded before it" do
    hire = recorded("pending", started_on: (@tenant.today + 30).iso8601)
    in_tenant { system_handler.change_title(hire.id, "Lead", provider: "espalia", effective_on: (@tenant.today + 1).iso8601) }

    assert correct((@tenant.today + 40).iso8601, person: hire)[:changed]
    assert_equal @tenant.today + 40, aggregate(hire).recorded_start
  end

  should "refuse anyone who has left, or is back on a return" do
    away = lambda do |*spells|
      recorded("employed").tap do |person|
        spells.each_slice(2) do |left, back|
          call(Operations::OrgGraph::RecordLeaving, { person_id: person.id, effective_on: left })
          call(Operations::OrgGraph::RecordReturn, { person_id: person.id, effective_on: back }) if back
        end
      end
    end
    corrected_return = away.("2026-04-30", "2026-06-01").tap do |person|
      call(Operations::OrgGraph::CorrectReturn, { person_id: person.id, effective_on: "2026-06-05", current_returned_on: "2026-06-01" })
    end
    {
      "a leaver" => away.("2026-03-01"),
      "a leaver with an earlier time away" => away.("2025-09-30", "2025-12-01", "2026-04-30"),
      "someone back on a return" => away.("2026-04-30", "2026-06-01"),
      "someone back on a corrected return" => corrected_return
    }.each do |shape, person|
      error = assert_raises(Operations::Base::ParameterError, shape) { correct("2025-05-01", person:) }
      assert_equal "A start date can be corrected only for a hire yet to start, or someone at work who has never left", error.message, shape
    end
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

  def aggregate(person = @ada) = in_tenant { OrgGraph::Repository.new.load_person(person.id) }

  def recorded(status, **dates)
    in_tenant do
      create(:person, tenant: @tenant).tap do |person|
        system_handler.record_person(person.id, provider: "espalia", effective_on: "2025-06-01", employment_status: status, **dates)
      end
    end
  end

  def employment(person)
    events = Rails.configuration.event_store.read.stream(in_tenant { EventStreamNaming.person_stream(person.id) }).to_a
    in_tenant { OrgGraph::Projections::History.employment_status(events) }.map { |from, status| [ from.to_date, status ] }
  end

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def call(operation, params, as: @admin) = in_tenant { operation.call(context: context_for(as), params:) }

  def correct(on, as: @admin, person: @ada)
    call(Operations::OrgGraph::CorrectStartDate, { person_id: person.id, started_on: on, current_started_on: held_start(person) }, as:)
  end

  def held_start(person) = aggregate(person).recorded_start&.iso8601.to_s

  def assert_refused(words, on)
    error = assert_raises(Operations::Base::ParameterError) { correct(on) }
    assert_equal words, error.message
  end
end
