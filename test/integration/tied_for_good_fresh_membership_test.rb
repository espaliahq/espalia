# frozen_string_literal: true

require "test_helper"

# Giving a person a login whose membership here is tied for good ends that
# membership and starts a fresh one, a plain member that inherits nothing.
class TiedForGoodFreshMembershipTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    @login = create(:user, email: "moved@example.com")
    @ended = create(:tenant_user, tenant: @tenant, user: @login, person: nil, role: :admin)
    @ended.update_columns(tied_person_id: SecureRandom.uuid, org_graph_editor: true, team_planner: true)
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    @token = Mcp::AccessToken.create!(application: @client, resource_owner_id: @login.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
    @person = create(:person, tenant: @tenant, email: @login.email)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "end the membership tied for good and link a fresh plain member" do
    assert_equal @login.id, @person.ensure_user!&.id

    @ended.reload
    assert_nil @ended.user_id
    assert_not_nil @ended.forgotten_at
    fresh = TenantUser.find_by!(tenant: @tenant, user: @login)
    assert_not_equal @ended.id, fresh.id
    assert_equal @person.id, fresh.person_id
    assert_predicate fresh, :member?
    assert_not fresh.org_graph_editor
    assert_not fresh.team_planner
    assert_predicate @token.reload, :revoked?
  end

  should "drop the ended membership's notifications here, so the fresh member inherits none" do
    other = create(:tenant)
    ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, user: @login, person: nil) }
    FeedbackReceivedNotifier.with(tenant_id: @tenant.id).deliver([ @login ])
    FeedbackReceivedNotifier.with(tenant_id: other.id).deliver([ @login ])

    @person.ensure_user!

    assert_equal [ other.id ], Noticed::Notification.where(recipient: @login).map { it.event.params[:tenant_id] }
  end

  should "end a membership whose person row was destroyed before the next reconcile, and link a fresh member" do
    gone = create(:person, tenant: @tenant)
    @ended.update_columns(tied_person_id: nil)
    @ended.link_to!(gone, match: :admin)
    gone.destroy!

    assert_equal @login.id, @person.ensure_user!&.id

    assert_not_nil @ended.reload.forgotten_at
    fresh = TenantUser.find_by!(tenant: @tenant, user: @login)
    assert_not_equal @ended.id, fresh.id
    assert_equal @person.id, fresh.person_id
    assert_predicate fresh, :member?
  end

  should "keep a membership tied to someone who has only left, and link it" do
    leaver = create(:person, tenant: @tenant, status: "inactive")
    @ended.update_columns(tied_person_id: leaver.id)

    assert_equal @login.id, @person.ensure_user!&.id

    assert_equal @person.id, @ended.reload.person_id
    assert_equal 1, TenantUser.where(tenant: @tenant, user: @login).count
  end

  should "leave the login's membership elsewhere alone" do
    other = create(:tenant)
    elsewhere = ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, user: @login, person: nil) }
    elsewhere.update_columns(tied_person_id: SecureRandom.uuid)

    @person.ensure_user!

    assert_equal @login.id, elsewhere.reload.user_id
  end
end
