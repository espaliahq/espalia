# frozen_string_literal: true

require "test_helper"

# Two leavings marked at once, on two connections, each of one of the
# organisation's two admins.
class OrgGraph::MarkLeftLockingTest < ActiveSupport::TestCase
  include OrgGraphFixture
  include TwoConnectionRace

  self.use_transactional_tests = false

  setup do
    @tenant = create(:tenant, org_graph_people_projected_at: Time.current)
    @org = build_org_graph(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admins = %w[first second].map do |name|
        create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant, email: "#{name}@example.com"))
      end
      @editors = 2.times.map do
        create(:tenant_user, tenant: @tenant, role: :member, org_graph_editor: true, person: create(:person, tenant: @tenant))
      end
    end
  end

  teardown { purge(@tenant) if @tenant && !@writers_unconfirmed }

  should "make the second leaving wait for the first, then refuse it as it would leave no admin" do
    results = race(first: -> { mark_left(0) }, second: -> { mark_left(1) })

    assert_equal [ :committed, "This would leave the organisation with no admin. Make someone else an admin first" ], results
    assert_equal %w[inactive active], @admins.map { it.person.reload.status }
  end

  private

  def mark_left(index)
    editor = @editors[index]
    OrgGraph::CommandHandler.new(actor: AuthorizationContext.new(user: editor.user, tenant_user: editor, person: editor.person))
                            .mark_left(@admins[index].person.id, effective_on: Date.current)
  end
end
