# frozen_string_literal: true

require "test_helper"

# A leaver who comes back signs in, is linked and reaches MCP with a fresh
# grant, with no admin step, however the HRIS brings them back.
class LeaverReturnTest < ActionDispatch::IntegrationTest
  PASSWORD = "password123"
  ADDRESS = "alice@example.com"

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    @tenant.claim_hris_facts!
    @employees = JSON.parse(Rails.root.join("test/fixtures/files/hibob/people_search_response.json").read)["employees"]
    sync(@employees)
    @alice = ActsAsTenant.with_tenant(@tenant) { Person.find_by!(external_id: "bob-001") }
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  context "the same person, taken back by the HRIS" do
    setup do
      @account = account_for(ADDRESS)
      @membership = member(@account, person: @alice)
      sync(employees(alice: { "isActive" => false }))
      assert_not @account.admitted_to?(@tenant), "refused once they have left"
    end

    should "sign in, keep their link and reach MCP with a fresh grant" do
      sync(@employees)

      assert_no_difference -> { Person.unscoped.count } do
        sign_in_and_visit(ADDRESS)
      end
      assert_response :success
      assert_equal @alice.id, @membership.reload.person_id
      assert_mcp_accepts fresh_token(@account)
    end

    should "refuse a second HRIS id carrying their address, and make no second row" do
      result = sync(employees(alice: { "isActive" => false }) + [ newcomer("bob-099", ADDRESS) ])

      assert_includes result[:errors].map { it.values_at(:external_id, :error) },
                      [ "bob-099", "Email belongs to a person with another HRIS id (bob-001); not merged" ]
      assert_equal [ @alice.id ], ActsAsTenant.with_tenant(@tenant) { Person.where("LOWER(email) = ?", ADDRESS).ids }
    end
  end

  context "a login with no person whose address is the leaver's" do
    setup do
      sync(employees(alice: { "isActive" => false }))
      @account = account_for(ADDRESS)
      @membership = member(@account, person: nil)
    end

    should "be refused while the leaver is away" do
      sign_in_and_visit(ADDRESS)

      assert_redirected_to new_user_session_path
      assert_nil @membership.reload.person_id
    end

    should "be linked to them once the HRIS takes them back" do
      sync(@employees)

      sign_in_and_visit(ADDRESS)

      assert_response :success
      assert_equal @alice.id, @membership.reload.person_id
      assert_mcp_accepts fresh_token(@account)
    end

    should "end when the HRIS moves the leaver to another address, so a newcomer reusing it signs up afresh" do
      sync(employees(alice: { "isActive" => false, "email" => "alice.before@example.com" }))

      assert_not_nil TenantUser.unscoped.find(@membership.id).forgotten_at
      assert_not_equal ADDRESS, @account.reload.email

      arrival = arrive_with_no_admin_step("bob-099")
      assert_not_equal @account.id, arrival.user.id, "the old login keeps none of the newcomer's access"
    end

    should "leave the address free for a newcomer with no login of their own" do
      @membership.destroy!
      @account.destroy!
      sync(employees(alice: { "isActive" => false, "email" => "alice.before@example.com" }))

      arrive_with_no_admin_step("bob-099")
    end
  end

  context "a leaver who is forgotten" do
    should "leave their address free for a newcomer, who signs in with no admin step" do
      sync(employees(alice: { "isActive" => false }))
      member(account_for(ADDRESS), person: nil)
      forget(@alice)
      sync([ newcomer("bob-099", ADDRESS) ])
      arrival = ActsAsTenant.with_tenant(@tenant) { Person.find_by!(external_id: "bob-099") }

      account = arrival.ensure_user!
      account.update!(password: PASSWORD)
      sign_in_and_visit(ADDRESS)

      assert_response :success
      assert_equal arrival.id, ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by!(user: account).person_id }
      assert_not_equal @alice.id, arrival.id, "the history the forgotten person left keys on their own row"
      assert_mcp_accepts fresh_token(account)
    end
  end

  context "MCP with a login that has no person" do
    should "accept an ordinary one's token" do
      account = account_for("contractor@example.com")
      member(account, person: nil)

      assert_mcp_accepts fresh_token(account)
    end

    should "refuse a token whose login carries a leaver's address" do
      account = account_for(ADDRESS)
      member(account, person: nil)
      token = fresh_token(account)
      sync(employees(alice: { "isActive" => false }))

      post_mcp(token)

      assert_response :unauthorized
    end
  end

  private

  def sync(employees)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    client = Minitest::Mock.new
    client.expect(:search_people, employees, show_inactive: true)
    adapter.instance_variable_set(:@client, client)
    ActsAsTenant.with_tenant(@tenant) { adapter.sync_people }
  end

  def employees(alice:)
    @employees.deep_dup.each { it.merge!(alice) if it["id"] == "bob-001" }
  end

  def newcomer(id, email)
    @employees.find { it["id"] == "bob-002" }.deep_dup
      .merge("id" => id, "email" => email, "firstName" => "Ali", "surname" => "Newcomer", "displayName" => "Ali Newcomer")
  end

  def forget(person)
    ActsAsTenant.with_tenant(@tenant) do
      admin = create(:tenant_user, tenant: @tenant, role: :admin)
      OrgGraph::Forgetting.new(@tenant, hris: nil)
        .forget(person.id, requested_by: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil), before_due: true)
    end
    assert person.reload.forgotten?
  end

  def account_for(email) = create(:user, email:, password: PASSWORD)

  def arrive_with_no_admin_step(id)
    sign_in_and_visit(ADDRESS)
    assert_redirected_to new_user_session_path, "the old password opens nothing"

    sync(employees(alice: { "isActive" => false, "email" => "alice.before@example.com" }) + [ newcomer(id, ADDRESS) ])
    arrival = ActsAsTenant.with_tenant(@tenant) { Person.find_by!(external_id: id) }
    arrival.ensure_user!.update!(password: PASSWORD)
    sign_in_and_visit(ADDRESS)

    assert_response :success
    assert_equal arrival.id, ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by!(user: arrival.reload.user).person_id }
    assert_mcp_accepts fresh_token(arrival.user)
    arrival
  end

  def member(account, person:)
    ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, user: account, person:) }
  end

  def sign_in_and_visit(email)
    post user_session_path, params: { user: { email:, password: PASSWORD } }
    get root_path
  end

  def fresh_token(account)
    Mcp::AccessToken.create!(application: @client, resource_owner_id: account.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end

  def post_mcp(token)
    post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "initialize" }.to_json,
                          headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{token.token}" }
  end

  def assert_mcp_accepts(token)
    post_mcp(token)
    assert_response :success
  end
end
