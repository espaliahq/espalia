# frozen_string_literal: true

require "test_helper"
require "rake"

class AccountsEndLeaverMcpAccessTaskTest < ActiveSupport::TestCase
  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    @tenant = create(:tenant)
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    @leaver_login = create(:user, email: "leaver@example.com")
    @stray_login = create(:user, email: "stray@example.com")
    @stayer_login = create(:user, email: "stayer@example.com")
    in_tenant do
      @leaver = create(:person, tenant: @tenant, email: "leaver@example.com")
      create(:tenant_user, tenant: @tenant, user: @leaver_login, person: @leaver)
      @gone = create(:person, tenant: @tenant, email: "stray@example.com")
      create(:tenant_user, tenant: @tenant, user: @stray_login, person: nil)
      create(:tenant_user, tenant: @tenant, user: @stayer_login, person: create(:person, tenant: @tenant, email: "stayer@example.com"))
    end
    @tokens = [ @leaver_login, @stray_login, @stayer_login ].map { token_for(it) }
    # As main left them: gone, with tokens never revoked.
    @leaver.update_columns(status: "inactive")
    @gone.update_columns(status: "inactive")
  end

  should "say on a dry run which logins it would end, by id, and change nothing" do
    output = run_task

    assert_includes output, "would_end: 2 login(s), 2 live token(s)"
    assert_includes output, "would_end tenant #{@tenant.id} login #{@leaver_login.id} (linked): 1 token(s)"
    assert_includes output, "would_end tenant #{@tenant.id} login #{@stray_login.id} (no person): 1 token(s)"
    assert_no_match(/@example\.com/, output)
    assert_equal [ false, false, false ], @tokens.map { it.reload.revoked? }
  end

  should "end only the logins the tenant does not admit once it writes" do
    output = run_task("WRITE" => "1")

    assert_includes output, "ended: 2 login(s), 2 live token(s)"
    assert_equal [ true, true, false ], @tokens.map { it.reload.revoked? }
  end

  should "skip a login its tenant admits again by the time it runs" do
    sweep = LeaverMcpAccessSweep.new(write: true)
    refused = sweep.send(:candidates)
    @leaver.update_columns(status: "active")

    results = sweep.stub(:candidates, refused) { sweep.call }

    assert_equal %i[admitted ended], results.map(&:outcome).sort
    assert_not_predicate @tokens.first.reload, :revoked?
  end

  should "say a login is gone, not admitted, when its membership is forgotten meanwhile" do
    sweep = LeaverMcpAccessSweep.new(write: true)
    refused = sweep.send(:candidates)
    ActsAsTenant.without_tenant { TenantUser.find_by!(user: @leaver_login) }.update_columns(user_id: nil, forgotten_at: Time.current)

    results = sweep.stub(:candidates, refused) { sweep.call }

    assert_equal %i[ended gone], results.map(&:outcome).sort
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def token_for(account)
    Mcp::AccessToken.create!(application: @client, resource_owner_id: account.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end

  def run_task(vars = {})
    old = vars.keys.index_with { ENV[it] }
    vars.each { |key, value| ENV[key] = value }
    capture_io { Rake::Task["accounts:end_leaver_mcp_access"].invoke }.join
  ensure
    Rake::Task["accounts:end_leaver_mcp_access"].reenable
    old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end
end
