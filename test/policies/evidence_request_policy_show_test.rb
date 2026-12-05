# frozen_string_literal: true

require "test_helper"

# Who reads one request. G manages M, who manages R; W and Y sit outside
# that line, and K reports to R.
class EvidenceRequestPolicyShowTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @g = create(:person, tenant: @tenant, name: "Grace")
    @m = create(:person, tenant: @tenant, name: "Milo", manager_id: @g.id)
    @r = create(:person, tenant: @tenant, name: "Rae", manager_id: @m.id)
    @k = create(:person, tenant: @tenant, name: "Kit", manager_id: @r.id)
    @w = create(:person, tenant: @tenant, name: "Wren")
    @y = create(:person, tenant: @tenant, name: "Yuki")
    @framework_id = SecureRandom.uuid_v7

    @own = ask(by: @r, of: @y, about: @r)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  def ask(by:, of:, about:)
    create(:evidence_request, tenant: @tenant, requester: by, requestee: of, person_id: about.id, framework_id: @framework_id)
  end

  def ctx(person, tenant_user: nil) = AuthorizationContext.new(user: tenant_user&.user, tenant_user: tenant_user, person: person)
  def show?(person, request, tenant_user: nil) = EvidenceRequestPolicy.new(ctx(person, tenant_user: tenant_user), request).show?

  should "open a request to its requester and its requestee" do
    assert show?(@r, @own)
    assert show?(@y, @own)
  end

  should "open a request someone made about themselves to everyone above them" do
    assert show?(@m, @own)
    assert show?(@g, @own)
  end

  should "open nothing to the line that it can act on" do
    policy = EvidenceRequestPolicy.new(ctx(@m), @own)
    assert_not policy.respond?
    assert_not policy.decline?
    assert_not policy.cancel?
    assert_not policy.nudge?
  end

  should "refuse someone outside the line" do
    assert_not show?(@w, @own)
    assert_not show?(@k, @own)
  end

  should "refuse a manager of the requestee a request about someone else" do
    asked_of_r = ask(by: @w, of: @r, about: @w)
    assert_not show?(@m, asked_of_r)
    assert_not show?(@g, asked_of_r)
  end

  should "refuse a manager of the writer an item about someone else" do
    given = create(:evidence_item, tenant: @tenant, author: @r, person_id: @w.id, source: "peer")
    assert_not EvidencePolicy.new(ctx(@m), given).show?
    assert_not EvidencePolicy.new(ctx(@g), given).show?
  end

  should "refuse a request R made about someone else" do
    about_k = ask(by: @r, of: @y, about: @k)
    about_w = ask(by: @r, of: @y, about: @w)
    assert_not show?(@m, about_k)
    assert_not show?(@m, about_w)
  end

  should "refuse a request about R that R didn't make" do
    by_manager = ask(by: @g, of: @y, about: @r)
    assert_not show?(@m, by_manager)

    delegate = create(:person, tenant: @tenant, name: "Dana")
    create(:manager_assessment_delegation, tenant: @tenant, person_id: @r.id, framework_id: @framework_id,
                                           delegate_person_id: delegate.id, granted_by_id: @m.id)
    assert_not show?(@m, ask(by: delegate, of: @y, about: @r))

    admin = create(:person, tenant: @tenant, name: "Ada")
    create(:tenant_user, tenant: @tenant, user: create(:user), person: admin, role: :admin)
    assert_not show?(@m, ask(by: admin, of: @y, about: @r))
  end

  should "refuse a delegate, a recorded rater and an admin who are not a party" do
    delegate = create(:person, tenant: @tenant, name: "Dana")
    create(:manager_assessment_delegation, tenant: @tenant, person_id: @r.id, framework_id: @framework_id,
                                           delegate_person_id: delegate.id, granted_by_id: @m.id)
    rater = create(:person, tenant: @tenant, name: "Rory")
    create(:recorded_reporting_manager, tenant: @tenant, person_id: @r.id, framework_id: @framework_id, manager_id: rater.id)
    admin = create(:person, tenant: @tenant, name: "Ada")
    admin_tu = create(:tenant_user, tenant: @tenant, user: create(:user), person: admin, role: :admin)

    assert_not show?(delegate, @own)
    assert_not show?(rater, @own)
    assert_not show?(admin, @own, tenant_user: admin_tu)
  end

  should "refuse a manager who has left" do
    @m.update!(status: "inactive")
    assert_not show?(@m, @own)
    assert show?(@g, @own), "the line still runs through a manager who has left"
  end

  should "refuse a forgotten manager" do
    @m.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    assert_not show?(@m, @own)
  end

  should "refuse the line once R is forgotten" do
    @r.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    assert_not show?(@m, @own)
    assert_not show?(@g, @own)
  end

  should "refuse the requester and the requestee once the person it is about is forgotten" do
    about_k = ask(by: @m, of: @y, about: @k)
    @k.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    assert_not show?(@m, about_k)
    assert_not show?(@y, about_k)

    @r.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    assert_not show?(@y, @own)
  end

  should "keep a closed request shut to its requester and its requestee" do
    about_k = ask(by: @m, of: @y, about: @k)
    @k.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    about_k.update_columns(status: "closed")

    assert_not show?(@m, about_k)
    assert_not show?(@y, about_k)
    assert_not show?(@g, about_k)
  end
end
