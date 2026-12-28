# frozen_string_literal: true

require "test_helper"

# A token issued before its membership was tied is refused while the tie
# holds, and the link that admits the membership again ends it.
class TiedMembershipMcpTest < ActionDispatch::IntegrationTest
  setup do
    @tenant = create(:tenant)
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    @login = create(:user, email: "moved@example.com")
    ActsAsTenant.with_tenant(@tenant) do
      @leaver = create(:person, tenant: @tenant, status: "inactive")
      @tied = create(:tenant_user, tenant: @tenant, user: @login, person: nil)
    end
    @tied.update_columns(tied_person_id: @leaver.id)
    @token = Mcp::AccessToken.create!(application: @client, resource_owner_id: @login.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  should "refuse the token while the membership is tied to someone who has left" do
    post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "resources/list" }.to_json,
                          headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{@token.token}" }

    assert_response :unauthorized
    assert_equal "token error: membership_revoked", JSON.parse(response.body).dig("error", "message")
  end

  should "end the token when a person carrying the login's address is provisioned" do
    successor = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: @login.email) }

    assert_equal @login.id, successor.ensure_user!&.id
    assert_equal successor.id, @tied.reload.person_id
    assert_predicate @token.reload, :revoked?
  end

  should "refuse, to be retried, a link whose membership was tied after its tokens were checked" do
    untied = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: create(:user), person: nil) }
    token = Mcp::AccessToken.create!(application: @client, resource_owner_id: untied.user_id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
    chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }
    handler = AccountGrants::CommandHandler.new
    leaver = @leaver
    handler.define_singleton_method(:end_tied_mcp_access) do |account|
      super(account).tap { TenantUser.unscoped.where(id: account.id).update_all(tied_person_id: leaver.id) }
    end

    ActsAsTenant.with_tenant(@tenant) do
      assert_raises(AccountGrants::Aggregate::TieChanged) { handler.link_account(untied, chosen, match: :admin) }
      assert_nil untied.reload.person_id
      untied.update_columns(tied_person_id: leaver.id)

      untied.link_to!(chosen, match: :admin)
    end
    assert_equal chosen.id, untied.reload.person_id
    assert_predicate token.reload, :revoked?
  end

  should "end the token when an admin links the membership" do
    chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }

    ActsAsTenant.with_tenant(@tenant) { @tied.link_to!(chosen, match: :admin) }

    assert_predicate @token.reload, :revoked?
  end

  should "leave the token alone when a membership with no tie is linked" do
    @tied.update_columns(tied_person_id: nil)
    chosen = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) }

    ActsAsTenant.with_tenant(@tenant) { @tied.link_to!(chosen, match: :admin) }

    assert_not_predicate @token.reload, :revoked?
  end

  should "keep the token when the link is refused" do
    gone = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, status: "inactive") }

    assert_raises(AccountGrants::Aggregate::PersonLeft) do
      ActsAsTenant.with_tenant(@tenant) { @tied.link_to!(gone, match: :admin) }
    end
    assert_not_predicate @token.reload, :revoked?
  end
end
