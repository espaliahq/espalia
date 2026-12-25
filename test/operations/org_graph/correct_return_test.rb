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
    assert_equal({ person_id: @ada.id, status: "returned", effective_on: "2026-06-10", changed: true },
                 correct("2026-06-10"))

    assert_equal Date.new(2026, 6, 10), aggregate.returned_on
    assert_equal "active", @ada.reload.status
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

  should "refuse a return before the leaving it followed, or after today" do
    assert_refused "They left on 2026-04-30, the earliest return date", "2026-04-15"

    tomorrow = @tenant.today + 1
    assert_refused "A return date can't be after today, #{@tenant.today.iso8601}", tomorrow.iso8601
    assert_equal Date.new(2026, 6, 1), aggregate.returned_on
  end

  should "refuse a return that would leave a membership recorded under the current one in their time away" do
    in_tenant { system_handler.set_membership(@ada.id, @org[:payments], provider: "espalia", effective_on: "2026-06-02", allocation: 0.5) }

    assert_refused "Can't move the return to 2026-06-10: a membership on 2026-06-02 was recorded under the return it replaces", "2026-06-10"
  end

  should "refuse someone who hasn't returned" do
    error = assert_raises(Operations::Base::ParameterError) do
      call(Operations::OrgGraph::CorrectReturn, { person_id: @org[:brook].id, effective_on: "2026-06-10" })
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

  def system_handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)

  def aggregate = in_tenant { OrgGraph::Repository.new.load_person(@ada.id) }

  def context_for(tenant_user) = AuthorizationContext.new(user: tenant_user.user, tenant_user:, person: tenant_user.person)

  def call(operation, params, as: @admin) = in_tenant { operation.call(context: context_for(as), params:) }

  def correct(on, as: @admin) = call(Operations::OrgGraph::CorrectReturn, { person_id: @ada.id, effective_on: on }, as:)

  def assert_refused(words, on)
    error = assert_raises(Operations::Base::ParameterError) { correct(on) }
    assert_equal words, error.message
  end
end
