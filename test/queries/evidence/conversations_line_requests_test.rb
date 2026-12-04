# frozen_string_literal: true

require "test_helper"

# The requests a report made about themselves, as their manager line reads
# them in the report group. G manages M, who manages R; R manages K; Y and W
# sit outside the line.
class Evidence::ConversationsLineRequestsTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    @framework_id = SecureRandom.uuid_v7
    ActsAsTenant.with_tenant(@tenant) do
      @g = create(:person, tenant: @tenant, name: "Grace")
      @m = create(:person, tenant: @tenant, name: "Milo", manager: @g)
      @r = create(:person, tenant: @tenant, name: "Rae", manager: @m)
      @k = create(:person, tenant: @tenant, name: "Kit", manager: @r)
      @y = create(:person, tenant: @tenant, name: "Yuki")
      @w = create(:person, tenant: @tenant, name: "Wren")
      [ @g, @m, @r, @k, @y, @w ].each do |person|
        create(:person_framework_assignment, tenant: @tenant, person_id: person.id, framework_id: @framework_id)
      end
    end
  end

  def conversations(viewer, scope: "team", group: "report")
    ActsAsTenant.with_tenant(@tenant) { Evidence::Conversations.new(viewer, group: group, scope: scope).tap(&:all) }
  end

  def ask(from:, to:, about:, at: 3.days.ago, **attrs)
    ActsAsTenant.with_tenant(@tenant) do
      create(:evidence_request, tenant: @tenant, requester: from, requestee: to, person_id: about.id,
                                framework_id: @framework_id, requested_at: at, **attrs)
    end
  end

  def answer(author:, about:, at: 1.hour.ago)
    ActsAsTenant.with_tenant(@tenant) do
      create(:evidence_item, tenant: @tenant, author: author, person_id: about.id, framework_id: @framework_id,
                             source: "peer", recorded_at: at)
    end
  end

  def request_ids(convos, group: "report")
    convos.all(group: group).flat_map(&:messages).filter_map { |m| m.request&.id }.uniq
  end

  def show?(viewer, request)
    ActsAsTenant.with_tenant(@tenant) do
      EvidenceRequestPolicy.new(AuthorizationContext.new(user: nil, tenant_user: nil, person: viewer), request).show?
    end
  end

  should "put a request a report made about themselves in that report's thread" do
    own = ask(from: @r, to: @y, about: @r)

    thread = conversations(@m).find(@r.id)
    assert_equal [ own.id ], thread.messages.filter_map { |m| m.request&.id }
    assert_not thread.owes
    assert_not thread.waiting
  end

  should "keep its reply and its decline with it" do
    reply = answer(author: @y, about: @r)
    answered = ask(from: @r, to: @y, about: @r, status: "responded", evidence_id: reply.id)
    declined = ask(from: @r, to: @w, about: @r, status: "declined", decline_reason: "Not close enough to the work",
                                                declined_at: 2.days.ago)

    kinds = conversations(@m).find(@r.id).messages.map { |m| [ m.kind, m.request&.id ] }
    assert_includes kinds, [ :reply, answered.id ]
    assert_includes kinds, [ :declined, declined.id ]
  end

  should "leave the person group as it was" do
    reply = answer(author: @y, about: @r)
    ask(from: @r, to: @y, about: @r, status: "responded", evidence_id: reply.id)

    people = conversations(@m, group: "person")
    assert_empty request_ids(people, group: "person")
    assert_equal [ :feedback ], people.find(@y.id).messages.map(&:kind)
  end

  should "reach a skip-level under the whole org, and nobody under My feedback" do
    own = ask(from: @r, to: @y, about: @r)

    assert_empty request_ids(conversations(@g, scope: "team"))
    assert_equal [ own.id ], request_ids(conversations(@g, scope: "org"))
    assert_empty request_ids(conversations(@m, scope: "mine"))
  end

  should "leave out requests the report made about someone else, or that someone else made" do
    ask(from: @r, to: @y, about: @k)
    ask(from: @g, to: @y, about: @r)
    ask(from: @w, to: @r, about: @w)

    assert_empty request_ids(conversations(@m, scope: "org"))
  end

  should "leave out a report the viewer reaches only through a rating delegation" do
    ActsAsTenant.with_tenant(@tenant) do
      create(:manager_assessment_delegation, tenant: @tenant, person_id: @r.id, framework_id: @framework_id,
                                             delegate_person_id: @w.id, granted_by_id: @m.id)
    end
    ask(from: @r, to: @y, about: @r)

    assert_empty request_ids(conversations(@w))
  end

  should "list nothing for a manager who has left" do
    ask(from: @r, to: @y, about: @r)
    @m.update_columns(status: "inactive")

    assert_empty request_ids(conversations(@m.reload))
  end

  should "list exactly the requests show? opens to the line" do
    readable = [ ask(from: @r, to: @y, about: @r), ask(from: @k, to: @w, about: @k) ]
    ask(from: @r, to: @y, about: @k)
    ask(from: @g, to: @y, about: @r)
    ask(from: @w, to: @k, about: @w)
    all = ActsAsTenant.with_tenant(@tenant) { EvidenceRequest.all.to_a }

    party = ->(viewer, request) { [ request.requested_by_id, request.requestee_person_id ].include?(viewer.id) }

    [ @g, @m, @r ].each do |viewer|
      listed = request_ids(conversations(viewer, scope: "org")) - all.select { |request| party.(viewer, request) }.map(&:id)
      opened = all.select { |request| show?(viewer, request) && !party.(viewer, request) }

      assert_equal opened.map(&:id).sort, listed.sort, "line requests for #{viewer.name}"
    end
    assert_equal readable.map(&:id).sort, all.select { |request| show?(@g, request) && !party.(@g, request) }.map(&:id).sort
  end
end
