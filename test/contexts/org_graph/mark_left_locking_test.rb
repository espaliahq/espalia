# frozen_string_literal: true

require "test_helper"

# Two leavings marked at once, on two connections, each of one of the
# organisation's two admins, by two platform admins: an editor can't mark an
# admin, and a tenant admin marking one is an admin the leavings leave. Then
# a leaving beside a role change, in both orders, including one that makes
# the member leaving the only admin; an editor's leaving or return beside a
# promotion of the person marked; and a leaving or return whose person changes
# address after the marking first reads them.
class OrgGraph::MarkLeftLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  ADMIN_ONLY = "Only a tenant admin can mark someone with admin access as left or returned"

  module PauseAfterFirstCheck
    private

    def authorize_marking!(person)
      super.tap { TwoConnectionRace::Midway.reached!(:marking_authorized) }
    end
  end
  OrgGraph::CommandHandler.prepend(PauseAfterFirstCheck)

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admins = %w[first second].map do |name|
        create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, email: "#{name}@example.com"))
      end
      @markers = 2.times.map do
        create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant),
                             user: create(:user, global_admin: true))
      end
    end
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make the second leaving wait for the first, then refuse it as it would leave no admin" do
    results = race(first: -> { mark_left(0) }, second: -> { mark_left(1) })

    assert_equal [ :committed, "This would leave the organisation with no admin. Make someone else an admin first" ], results
    assert_equal %w[inactive active], @admins.map { it.person.reload.status }
  end

  should "refuse the second of two tenant admins marking each other, as its own access has ended, and keep one admin" do
    refusal = nil
    second = lambda do
      mark_left(0, by: @admins[1])
    rescue OrgGraph::Authorization::Refused => e
      refusal = e.message
    end
    race(first: -> { mark_left(1, by: @admins[0]) }, second:)

    assert_equal "Only a tenant admin or an Org Graph editor can change the providers or people's facts", refusal
    assert_equal %w[active inactive], @admins.map { it.person.reload.status }
  end

  context "beside a role change demoting the other admin" do
    should "make the leaving wait for the demotion, then refuse it and write no leaving" do
      results = race(first: -> { demote(0) }, second: -> { mark_left(1) })

      assert_equal [ :committed, "This would leave the organisation with no admin. Make someone else an admin first" ], results
      assert_one_admin_left(roles: %w[member admin], statuses: %w[active active])
      assert_empty status_events(1)
    end

    should "make the demotion wait for the leaving, then refuse it" do
      results = race(first: -> { mark_left(1) }, second: -> { demote(0) })

      assert_equal [ :committed, "the organisation must keep an admin" ], results
      assert_one_admin_left(roles: %w[admin admin], statuses: %w[active inactive])
    end
  end

  context "beside a role change that makes the member leaving the only admin" do
    setup { @admins[1].update_columns(role: "member") }

    should "make the leaving wait for the swap, then refuse it and write no leaving" do
      results = race(first: -> { swap_admin }, second: -> { mark_left(1) })

      assert_equal [ :committed, "This would leave the organisation with no admin. Make someone else an admin first" ], results
      assert_one_admin_left(roles: %w[member admin], statuses: %w[active active])
      assert_empty status_events(1)
    end

    should "make the swap wait for the leaving, then refuse it" do
      results = race(first: -> { mark_left(1) }, second: -> { swap_admin })

      assert_equal [ :committed, "the organisation must keep an admin" ], results
      assert_one_admin_left(roles: %w[admin member], statuses: %w[active inactive])
    end
  end

  context "by an editor beside a role change promoting the member marked" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @editor = create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant))
        @member = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
      end
    end

    should "make the leaving wait for the promotion, then refuse it and write no leaving" do
      results = race(first: -> { promote }, second: -> { editor_marks(:mark_left) })

      assert_equal [ :committed, ADMIN_ONLY ], results
      assert_equal [ "admin", "active" ], [ @member.reload.role, @member.person.reload.status ]
      assert_empty status_events_of(@member.person)
    end

    should "make the promotion wait for the leaving, then promote someone who has left" do
      results = race(first: -> { editor_marks(:mark_left) }, second: -> { promote })

      assert_equal [ :committed, :committed ], results
      assert_equal [ "admin", "inactive" ], [ @member.reload.role, @member.person.reload.status ]
    end

    context "once they have left" do
      setup { ActsAsTenant.with_tenant(@tenant) { editor_marks(:mark_left, on: Date.current - 2) } }

      should "make the return wait for the promotion, then refuse it and write no return" do
        results = race(first: -> { promote }, second: -> { editor_marks(:mark_returned) })

        assert_equal [ :committed, ADMIN_ONLY ], results
        assert_equal [ "admin", "inactive" ], [ @member.reload.role, @member.person.reload.status ]
        assert_equal [ OrgGraph::Events::PersonLeft ], status_events_of(@member.person).map(&:class)
      end

      should "make the promotion wait for the return, then promote someone who is back" do
        results = race(first: -> { editor_marks(:mark_returned) }, second: -> { promote })

        assert_equal [ :committed, :committed ], results
        assert_equal [ "admin", "active" ], [ @member.reload.role, @member.person.reload.status ]
      end
    end
  end

  context "when the address of the person leaving changes after the marking first reads them" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @admins.each { it.update_columns(role: "member") }
        @sole_admin = create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "sole@example.com"))
        @leaver = create(:person, tenant: @tenant, email: "leaver@example.com")
      end
    end

    should "check the address the person holds once the leaving is written, and refuse it" do
      result = with_marking_paused_after_first_check do
        moved = in_thread { Person.where(id: @leaver.id).update_all(email: "sole@example.com") }.value
        assert_equal :committed, moved
      end

      assert_equal "This would leave the organisation with no admin. Make someone else an admin first", result
      assert_equal "active", @leaver.reload.status
      assert_empty status_events_of(@leaver)
    end
  end

  context "when the person marked takes the marking admin's own address after the marking first reads them" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @actor = create(:tenant_user, tenant: @tenant, role: :admin, person: nil, user: create(:user, email: "actor@example.com"))
        @leaver = create(:person, tenant: @tenant, email: "leaver@example.com")
      end
    end

    should "refuse the leaving as one of themselves, and write nothing" do
      result = with_marking_paused_after_first_check(by: @actor) do
        assert_equal :committed, in_thread { Person.where(id: @leaver.id).update_all(email: "actor@example.com") }.value
      end

      assert_equal "You can't mark yourself as left", result
      assert_equal "active", @leaver.reload.status
      assert_empty status_events_of(@leaver)
    end

    should "refuse the return as one of themselves, and write nothing" do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: @markers[0].user, tenant_user: @markers[0], person: @markers[0].person))
                                .mark_left(@leaver.id, effective_on: Date.current)
      end
      left = status_events_of(@leaver)
      assert_equal "inactive", @leaver.reload.status

      result = with_marking_paused_after_first_check(:mark_returned, by: @actor) do
        assert_equal :committed, in_thread { Person.where(id: @leaver.id).update_all(email: "actor@example.com") }.value
      end

      assert_equal "You can't mark yourself as returned", result
      assert_equal "inactive", @leaver.reload.status
      assert_equal left.map(&:event_id), status_events_of(@leaver).map(&:event_id)
    end
  end

  private

  def promote
    AccountGrants::CommandHandler.new.set_role(@member, "admin")
  end

  def editor_marks(command, on: Date.current)
    OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: @editor.user, tenant_user: @editor, person: @editor.person))
                            .public_send(command, @member.person.id, effective_on: on)
  rescue OrgGraph::Authorization::Refused => e
    raise e.message
  end

  # Stops the marking once its first authorization check passes, before it
  # writes, runs the block on another connection, then lets the marking finish.
  def with_marking_paused_after_first_check(command = :mark_left, by: @markers[0])
    @writers_unconfirmed = true
    reached, resume = Queue.new, Queue.new
    marking = in_thread do
      Thread.current.thread_variable_set(:midway, [ :marking_authorized, reached, resume ])
      OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: by.user, tenant_user: by, person: by.person))
                              .public_send(command, @leaver.id, effective_on: Date.current)
    end
    reached.pop(timeout: 15) or flunk("the marking never reached its first check: #{marking.join(1)&.value.inspect}")
    yield
    resume << true
    marking.join(15) ? marking.value : flunk("the marking never finished")
  ensure
    resume << true
    @writers_unconfirmed = !stopped?(marking) if marking
  end

  def demote(index)
    AccountGrants::CommandHandler.new.set_role(@admins[index], "member")
  rescue AccountGrants::Aggregate::LastAdmin => e
    raise e.message
  end

  def swap_admin
    handler = AccountGrants::CommandHandler.new
    handler.set_role(@admins[1], "admin")
    handler.set_role(@admins[0], "member")
  rescue AccountGrants::Aggregate::LastAdmin => e
    raise e.message
  end

  def assert_one_admin_left(roles:, statuses:)
    assert_equal roles, @admins.map { it.reload.role }
    assert_equal statuses, @admins.map { it.person.reload.status }
    assert ActsAsTenant.with_tenant(@tenant) { TenantUser.admitted_admins.exists? }
  end

  def status_events(index) = status_events_of(@admins[index].person)

  def status_events_of(person)
    ActsAsTenant.with_tenant(@tenant) do
      Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id))
           .of_type([ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]).to_a
    end
  end

  def mark_left(index, by: @markers[index])
    marker = by
    OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: marker.user, tenant_user: marker, person: marker.person))
                            .mark_left(@admins[index].person.id, effective_on: Date.current)
  end
end
