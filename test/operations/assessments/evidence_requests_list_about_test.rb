# frozen_string_literal: true

require "test_helper"

# evidence_requests_list with `about`: requests about one person, plus the
# ones they made about themselves when the caller is in their manager line.
# G manages M, who manages R; Y and W sit outside the line.
class Operations::Assessments::EvidenceRequestsListAboutTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @framework_id = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      @g = create(:person, tenant: @tenant, name: "Grace")
      @m = create(:person, tenant: @tenant, name: "Milo", manager: @g)
      @r = create(:person, tenant: @tenant, name: "Rae", manager: @m)
      @y = create(:person, tenant: @tenant, name: "Yuki")
      @w = create(:person, tenant: @tenant, name: "Wren")
    end
  end

  def ask(from:, to:, about:, **attrs)
    ActsAsTenant.with_tenant(@tenant) do
      create(:evidence_request, tenant: @tenant, requester: from, requestee: to, person_id: about.id,
                                framework_id: @framework_id, **attrs)
    end
  end

  def list(caller, **params)
    ActsAsTenant.with_tenant(@tenant) do
      context = AuthorizationContext.new(user: nil, tenant_user: nil, person: caller)
      Operations::Assessments::EvidenceRequestsList.call(context: context, params: params)
    end
  end

  def ids(rows) = rows.map { |row| row[:request_id] }

  should "list a report's requests about themselves to their manager line, with the decline reason" do
    own = ask(from: @r, to: @y, about: @r, status: "declined", decline_reason: "Not close enough to the work",
                                           declined_at: 1.day.ago)

    [ @m, @g ].each do |caller|
      rows = list(caller, about: @r.id)[:asked_by_them]
      assert_equal [ own.id ], ids(rows), "for #{caller.name}"
      assert_equal "Not close enough to the work", rows.first[:decline_reason]
    end
  end

  should "narrow the caller's own lists to the person" do
    about_r = ask(from: @m, to: @y, about: @r)
    ask(from: @m, to: @y, about: @w)

    result = list(@m, about: @r.id)
    assert_equal [ about_r.id ], ids(result[:outgoing])
    assert_empty result[:asked_by_them], "the caller's own request is in outgoing, not here"
  end

  should "leave asked_by_them out without `about`" do
    ask(from: @r, to: @y, about: @r)

    assert_not list(@m).key?(:asked_by_them)
  end

  should "refuse requests about the person that they didn't make" do
    ask(from: @g, to: @y, about: @r)
    ask(from: @w, to: @y, about: @r)

    assert_empty list(@m, about: @r.id)[:asked_by_them]
  end

  should "refuse requests the person made about someone else" do
    ask(from: @r, to: @y, about: @w)

    assert_empty list(@m, about: @w.id)[:asked_by_them]
    assert_empty list(@m, about: @r.id)[:asked_by_them]
  end

  should "refuse a caller outside the line, a requestee's manager, a leaver and a forgotten manager" do
    ask(from: @r, to: @y, about: @r)
    ask(from: @w, to: @r, about: @w)

    assert_empty list(@w, about: @r.id)[:asked_by_them]
    assert_empty list(@m, about: @w.id)[:asked_by_them]

    @m.update_columns(status: "inactive")
    assert_empty list(@m.reload, about: @r.id)[:asked_by_them]

    @g.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
    assert_empty list(@g.reload, about: @r.id)[:asked_by_them]
  end

  should "refuse an `about` that names nobody in the workspace" do
    [ "Rae", SecureRandom.uuid_v7 ].each do |about|
      assert_raises(Operations::Base::ParameterError) { list(@m, about: about) }
    end
  end

  should "list nothing about a forgotten person" do
    ask(from: @r, to: @y, about: @r)
    @r.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

    assert_empty list(@m, about: @r.id)[:asked_by_them]
  end

  should "list exactly what show? opens" do
    ask(from: @r, to: @y, about: @r)
    ask(from: @r, to: @w, about: @r)
    ask(from: @g, to: @y, about: @r)
    ask(from: @r, to: @m, about: @r)
    all = ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.where(person_id: @r.id).to_a }

    [ @g, @m, @y, @w ].each do |caller|
      context = AuthorizationContext.new(user: nil, tenant_user: nil, person: caller)
      opened = ActsAsTenant.with_tenant(@tenant) do
        all.select do |request|
          EvidenceRequestPolicy.new(context, request).show? &&
            ![ request.requested_by_id, request.requestee_person_id ].include?(caller.id)
        end
      end
      assert_equal opened.map(&:id).sort, ids(list(caller, about: @r.id)[:asked_by_them]).sort, "for #{caller.name}"
    end
  end
end
