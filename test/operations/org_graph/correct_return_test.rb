# frozen_string_literal: true

require "test_helper"

class Operations::OrgGraph::CorrectReturnTest < ActiveSupport::TestCase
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
    call(Operations::OrgGraph::RecordLeaving, { person_id: @ada.id, effective_on: "2026-04-30" })
    call(Operations::OrgGraph::RecordReturn, { person_id: @ada.id, effective_on: "2026-06-01" })
  end

  should "move the return, and settle the start against it" do
    assert_equal({ person_id: @ada.id, status: "returned", effective_on: "2026-06-10", changed: true, started_on: nil },
                 correct("2026-06-10"))

    assert_equal Date.new(2026, 6, 10), aggregate.returned_on
    assert_equal "active", @ada.reload.status
  end

  should "mark the return it writes as replacing the one before" do
    first = returns.last
    correct("2026-06-10")

    assert_equal [ nil, first.event_id ], returns.map { it.data[:replaces_return] }
  end

  should "refuse a correction made from a return date that has changed since" do
    correct("2026-06-05")

    error = assert_raises(Operations::Base::ParameterError) do
      call(Operations::OrgGraph::CorrectReturn, { person_id: @ada.id, effective_on: "2026-06-10", current_returned_on: "2026-06-01" })
    end
    assert_equal "Their return is now on 2026-06-05; read it again before correcting it", error.message
    assert_equal Date.new(2026, 6, 5), aggregate.returned_on
  end

  should "let an Org Graph editor correct a return" do
    assert correct("2026-06-05", as: @editor)[:changed]
  end

  should "change nothing for the return date already held" do
    assert_equal({ effective_on: "2026-06-01", changed: false }, correct("2026-06-01").slice(:effective_on, :changed))
  end

  should "record a return on the leaving date for the next day" do
    assert_equal "2026-05-01", correct("2026-04-30")[:effective_on]
  end

  should "leave a start on or before the leaving where it is" do
    assert_nil correct("2026-06-10")[:started_on]
    assert_equal Date.new(2025, 6, 1), aggregate.recorded_start
  end

  context "rehired by their HR system with a start after the leaving" do
    setup do
      in_tenant do
        @rehire = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-rehire")
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2025-01-01")
        sync = ->(on, status, **dates) { system_handler.sync_person(@rehire.id, provider: "hibob", effective_on: on, employment_status: status, **dates) }
        sync.("2025-01-01", "employed", started_on: "2025-01-01")
        sync.("2026-04-30", "left", started_on: "2025-01-01", left_on: "2026-04-30")
        sync.("2026-06-01", "employed", started_on: "2026-06-01")
        structure.set_fact_provider("employment_status", "espalia", effective_on: "2026-06-02")
      end
      @before = dated_history
    end

    should "move the start with the return, and say so" do
      assert_equal({ effective_on: "2026-06-05", changed: true, started_on: "2026-06-05" },
                   correct_rehire("2026-06-05").slice(:effective_on, :changed, :started_on))
      assert_equal [ Date.new(2026, 6, 5), Date.new(2026, 6, 5) ], rehire_aggregate.then { [ it.returned_on, it.recorded_start ] }
    end

    should "hold the start History shows when their HR system sends one from before the leaving (#1098)" do
      in_tenant do
        structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        structure.set_fact_provider("employment_status", "hibob", effective_on: "2026-06-03")
        system_handler.sync_person(@rehire.id, provider: "hibob", effective_on: "2026-06-03", employment_status: "employed",
                                               started_on: "2025-01-01")
        structure.set_fact_provider("employment_status", "espalia", effective_on: "2026-06-04")
      end
      assert_equal Date.new(2026, 6, 1), rehire_aggregate.recorded_start

      assert_equal "2026-06-10", correct_rehire("2026-06-10")[:started_on]
      assert_equal [ Date.new(2026, 6, 10), Date.new(2026, 6, 10) ], rehire_aggregate.then { [ it.returned_on, it.recorded_start ] }
      assert_equal [ Date.new(2026, 6, 10), "employed" ], dated_history.last
    end

    should "keep the first start when the corrected return cancels the leaving" do
      result = correct_rehire("2026-04-30")
      assert_equal "2026-05-01", result[:effective_on]
      assert_equal rehire_aggregate.recorded_start&.iso8601, result[:started_on]
      assert_equal Date.new(2025, 1, 1), rehire_aggregate.recorded_start
    end

    should "put the start and dated History back when the return goes back to its first date" do
      correct_rehire("2026-06-05")
      assert_equal "2026-06-01", correct_rehire("2026-06-01")[:started_on]

      assert_equal Date.new(2026, 6, 1), rehire_aggregate.recorded_start
      assert_equal @before, dated_history
    end
  end

  should "refuse a return before the leaving it followed, or after today" do
    assert_refused "They left on 2026-04-30, the earliest return date", "2026-04-15"

    tomorrow = @tenant.today + 1
    assert_refused "A return date can't be after today, #{@tenant.today.iso8601}", tomorrow.iso8601
    assert_equal Date.new(2026, 6, 1), aggregate.returned_on
  end

  should "refuse a return after a placement made between two returns, naming the latest date allowed" do
    in_tenant { system_handler.set_membership(@ada.id, @org[:payments], provider: "espalia", effective_on: "2026-06-02", allocation: 0.5) }

    assert_refused "Can't move the return to 2026-06-10: a membership on 2026-06-02 was recorded under the return it replaces, so the latest return date is 2026-06-02", "2026-06-10"
    assert correct("2026-06-02")[:changed]
  end

  should "refuse someone who hasn't returned" do
    error = assert_raises(Operations::Base::ParameterError) do
      call(Operations::OrgGraph::CorrectReturn, { person_id: @org[:brook].id, effective_on: "2026-06-10", current_returned_on: "2026-06-01" })
    end

    assert_equal "They haven't returned, so there's no return to correct", error.message
  end

  should "refuse correcting your own return" do
    in_tenant { @admin.update!(person: @ada) }

    assert_refused "You can't correct your own return", "2026-06-10"
  end

  should "refuse someone with neither the admin nor the editor right" do
    stranger = in_tenant { create(:tenant_user, tenant: @tenant, person: create(:person, tenant: @tenant)) }

    assert_raises(Pundit::NotAuthorizedError) { correct("2026-06-10", as: stranger) }
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def rehire_aggregate = in_tenant { OrgGraph::Repository.new.load_person(@rehire.id) }

  def correct_rehire(on) = call(Operations::OrgGraph::CorrectReturn, { person_id: @rehire.id, effective_on: on, current_returned_on: held_return(rehire_aggregate) })

  def dated_history
    in_tenant do
      events = Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@rehire.id)).to_a
      OrgGraph::Projections::History.employment_status(events)
    end
  end

  def system_handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  def returns = Rails.configuration.event_store.read.stream(in_tenant { EventStreamNaming.person_stream(@ada.id) }).of_type(OrgGraph::Events::PersonReturned).to_a

  def aggregate = in_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def call(operation, params, as: @admin) = in_tenant { operation.call(context: context_for(as), params:) }

  def correct(on, as: @admin) = call(Operations::OrgGraph::CorrectReturn, { person_id: @ada.id, effective_on: on, current_returned_on: held_return(aggregate) }, as:)

  def held_return(person) = person.returned_on&.iso8601.to_s

  def assert_refused(words, on)
    error = assert_raises(Operations::Base::ParameterError) { correct(on) }
    assert_equal words, error.message
  end
end
