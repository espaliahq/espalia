# frozen_string_literal: true

require "test_helper"

# A forget and a write that touches the same login, on two connections. Each
# order runs the first write to its commit point and holds it there, so the
# second must wait for it, then sees what it committed.
class OrgGraph::ForgettingLoginLockingTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze
  TODAY = Date.new(2033, 11, 13)
  EMAIL = "colleague@example.com"

  setup do
    @tenants = []
    @users = []
    @tenant = tenant
    @leaver = leaver(@tenant, "hb-1")
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
  end

  teardown do
    erase_tenants(@tenants)
    @client&.delete
  end

  context "a forget and provisioning the same login into another tenant" do
    setup do
      @leaver.update_columns(email: EMAIL)
      @login = login(EMAIL)
      @membership = member(@tenant, @login, person: @leaver)
      @other = tenant
      @newcomer = ActsAsTenant.with_tenant(@other) { create(:person, tenant: @other, email: EMAIL) }
    end

    should "give the newcomer a fresh account when the forget cleared the login it found" do
      _, account = in_order(forget, -> { @newcomer.ensure_user! })
      @users << account

      assert_not_equal @login.id, account.id
      assert_equal EMAIL, account.email
      assert_equal @newcomer.id, TenantUser.unscoped.find_by!(user_id: account.id, tenant_id: @other.id).person_id
      assert @login.reload.email.end_with?("@forgotten.invalid")
      assert_empty TenantUser.unscoped.where(user_id: @login.id)
    end

    should "keep the password of a login provisioned elsewhere before it was forgotten" do
      in_order(-> { @newcomer.ensure_user! }, forget)

      assert_equal @newcomer.id, TenantUser.unscoped.find_by!(user_id: @login.id, tenant_id: @other.id).person_id
      assert @login.reload.valid_password?("old-password-1")
      assert_equal EMAIL, @login.email
      assert TenantUser.unscoped.find(@membership.id).forgotten_at
    end
  end

  context "a forget of a person a login_address issue names" do
    setup do
      @login = login(EMAIL)
      member(@tenant, @login, person: @leaver)
      @leaver.update_columns(email: "renamed@example.com")
      issue(@tenant, @login, @leaver)
    end

    should "remove the issue with the person, keeping a linked-elsewhere login's issue there" do
      other = tenant
      elsewhere = ActsAsTenant.with_tenant(other) { create(:person, tenant: other, email: "moved@example.com") }
      member(other, @login, person: elsewhere)
      issue(other, @login, elsewhere)

      forget.call

      assert_equal [ [ other.id, elsewhere.id ] ], login_issues.pluck(:tenant_id, :person_id)
    end

    should "remove every issue naming the login once the forget clears it" do
      other = tenant
      issue(other, @login, ActsAsTenant.with_tenant(other) { create(:person, tenant: other) })

      forget.call

      assert @login.reload.email.end_with?("@forgotten.invalid")
      assert_empty login_issues
    end
  end

  context "a forget and a Google sign-in for the person" do
    should "refuse a sign-in that waited on the forget" do
      @leaver.update_columns(email: EMAIL)

      assert_equal [ nil, :no_matching_account ], in_order(forget, -> { User.from_google_omniauth(google_auth) }).last
      assert_not User.exists?(email: EMAIL)
    end

    should "find nothing by address once the forget cleared the login's address" do
      @leaver.update_columns(email: EMAIL)
      login = login(EMAIL)
      member(@tenant, login, person: @leaver)

      assert_equal [ nil, :no_matching_account ], in_order(forget, -> { User.from_google_omniauth(google_auth) }).last
      assert login.reload.email.end_with?("@forgotten.invalid")
      assert_nil login.uid
    end

    should "close a login the sign-in provisioned before the forget" do
      @leaver.update_columns(email: EMAIL)

      (user, _), = in_order(-> { User.from_google_omniauth(google_auth) }, forget)

      @users << user
      assert_nil user.reload.uid
      assert_empty TenantUser.unscoped.where(user_id: user.id)
    end
  end

  context "a forget and a grant to another account" do
    setup do
      member(@tenant, login(EMAIL), person: @leaver)
      @colleague = member(@tenant, login("other@example.com"), person: ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant) })
    end

    should "let a role change and a forget each wait for the other" do
      in_order(forget, as_tenant { AccountGrants::CommandHandler.new.set_role(@colleague, :admin) })
      assert_equal "admin", TenantUser.unscoped.find(@colleague.id).role

      @second = leaver(@tenant, "hb-2")
      member(@tenant, login("second@example.com"), person: @second)
      in_order(as_tenant { AccountGrants::CommandHandler.new.set_role(@colleague, :member) }, forget(@second))
      assert_equal "member", TenantUser.unscoped.find(@colleague.id).role
      assert @second.reload.forgotten?
    end

    should "let an editor grant and a forget each wait for the other" do
      in_order(forget, as_tenant { AccountGrants::CommandHandler.new.add(:org_graph_editor, @colleague) })
      assert TenantUser.unscoped.find(@colleague.id).org_graph_editor?

      @second = leaver(@tenant, "hb-2")
      member(@tenant, login("second@example.com"), person: @second)
      in_order(as_tenant { AccountGrants::CommandHandler.new.remove(:org_graph_editor, tenant_user_id: @colleague.id, person_id: @colleague.person_id) },
               forget(@second))
      assert_not TenantUser.unscoped.find(@colleague.id).org_graph_editor?
      assert @leaver.reload.forgotten?
      assert @second.reload.forgotten?
    end
  end

  context "a forget and a change of address for the same person" do
    setup do
      @leaver.update_columns(email: EMAIL)
      @login = login(EMAIL)
      member(@tenant, @login, person: @leaver)
    end

    should "refuse the change once the forget has erased the address" do
      _, changed = in_order(forget, as_tenant { @leaver.update(email: "renamed@example.com") })

      assert_not changed
      assert @leaver.reload.forgotten?
      assert @login.reload.email.end_with?("@forgotten.invalid")
    end

    should "move the login, then let the forget clear it" do
      changed, = in_order(as_tenant { @leaver.update(email: "renamed@example.com") }, forget)

      assert changed
      assert @leaver.reload.forgotten?
      assert @login.reload.email.end_with?("@forgotten.invalid")
    end
  end

  context "a change of address and provisioning the old address into another tenant" do
    setup do
      @person = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: EMAIL) }
      @login = login(EMAIL)
      member(@tenant, @login, person: @person)
      @other = tenant
      @newcomer = ActsAsTenant.with_tenant(@other) { create(:person, tenant: @other, email: EMAIL) }
    end

    should "give the newcomer a fresh account once the login has moved" do
      _, account = in_order(as_tenant { @person.update!(email: "renamed@example.com") }, -> { @newcomer.ensure_user! })
      @users << account

      assert_not_equal @login.id, account.id
      assert_equal "renamed@example.com", @login.reload.email
      assert_equal EMAIL, account.email
    end

    should "leave the login at the address the newcomer now shares" do
      in_order(-> { @newcomer.ensure_user! }, as_tenant { @person.update!(email: "renamed@example.com") })

      assert_equal EMAIL, @login.reload.email
      assert_equal "renamed@example.com", @person.reload.email
    end
  end

  context "two forgets of one login in two tenants" do
    setup do
      @login = login(EMAIL)
      @other = tenant
      @elsewhere = leaver(@other, "hb-9")
      member(@tenant, @login, person: @leaver)
      member(@other, @login, person: @elsewhere)
    end

    should "replace the credentials once the second commits, this tenant first" do
      credentials = [ mcp_credentials(@login, @tenant), mcp_credentials(@login, @other) ]

      in_order(forget, forget(@elsewhere, tenant: @other))

      assert_not @login.reload.valid_password?("old-password-1")
      credentials.each { assert_not_predicate it, :any? }
    end

    should "replace the credentials once the second commits, the other tenant first" do
      in_order(forget(@elsewhere, tenant: @other), forget)

      assert_not @login.reload.valid_password?("old-password-1")
      assert_empty TenantUser.unscoped.where(user_id: @login.id)
    end
  end

  context "two people with one address provisioned at once" do
    setup do
      @other = tenant
      @here = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: EMAIL) }
      @there = ActsAsTenant.with_tenant(@other) { create(:person, tenant: @other, email: EMAIL) }
    end

    should "link both to one account when the other commits it after this one's lookup" do
      elsewhere = nil
      fired = false
      # Callbacks run on the record, so the test's own methods are captured here.
      provision_there = -> { Thread.new { on_another_connection { @there.ensure_user! } }.value }
      hook = lambda do |_account|
        next if fired

        fired = true
        elsewhere = provision_there.call
      end
      User.set_callback(:validation, :before, hook, prepend: true)

      account = begin
        @here.ensure_user!
      ensure
        User.skip_callback(:validation, :before, hook)
      end

      assert fired
      assert_equal elsewhere.id, account.id
      assert_equal 1, User.where(email: EMAIL).count
      assert_equal [ account.id ], TenantUser.unscoped.where(tenant_id: [ @tenant.id, @other.id ], person_id: [ @here.id, @there.id ]).distinct.pluck(:user_id)
    end

    should "link both to one account when the other commits it between this one's validation and insert" do
      elsewhere = nil
      fired = false
      provision_there = -> { Thread.new { on_another_connection { @there.ensure_user! } }.value }
      hook = lambda do |_account|
        next if fired

        fired = true
        elsewhere = provision_there.call
      end
      User.set_callback(:validation, :after, hook)

      account = begin
        @here.ensure_user!
      ensure
        User.skip_callback(:validation, :after, hook)
      end

      assert fired
      assert_equal elsewhere.id, account.id
      assert_equal 1, User.where(email: EMAIL).count
      assert_equal [ account.id ], TenantUser.unscoped.where(tenant_id: [ @tenant.id, @other.id ], person_id: [ @here.id, @there.id ]).distinct.pluck(:user_id)
    end

    should "look again only once when the address is taken on every try" do
      attempts = 0
      taken = lambda do |account|
        attempts += 1
        account.errors.add(:email, :taken, value: account.email)
      end
      User.set_callback(:validate, :before, taken)

      lookups = 0
      look_up = lambda do |*|
        lookups += 1
        nil
      end

      User.stub(:lock_by_email, look_up) do
        assert_raises(ActiveRecord::RecordInvalid) { @here.ensure_user! }
      end
      assert_equal [ 2, 2 ], [ lookups, attempts ]
    ensure
      User.skip_callback(:validate, :before, taken)
    end

    should "raise any other validation failure of the account it creates without looking again" do
      attempts = 0
      refuse = lambda do |account|
        attempts += 1
        account.errors.add(:password, :too_short)
      end
      User.set_callback(:validate, :before, refuse)

      assert_raises(ActiveRecord::RecordInvalid) { @here.ensure_user! }
      assert_equal 1, attempts
    ensure
      User.skip_callback(:validate, :before, refuse)
    end

    should "raise a membership collision to a caller whose own transaction it runs in" do
      account = login(EMAIL)
      member(@other, account)
      here = Thread.current
      fired = false
      join_there = -> { Thread.new { on_another_connection { member(@tenant, account) } }.value }
      hook = lambda do |_membership|
        next if fired || Thread.current != here

        fired = true
        join_there.call
      end
      TenantUser.set_callback(:create, :before, hook)

      assert_raises(ActiveRecord::RecordNotUnique) do
        User.transaction { @here.ensure_user! }
      ensure
        TenantUser.skip_callback(:create, :before, hook)
      end
      assert fired
    end

    should "leave the retry to a caller whose own transaction it runs in" do
      attempts = 0
      here = Thread.current
      provision_there = -> { Thread.new { on_another_connection { @there.ensure_user! } }.value }
      hook = lambda do |_account|
        next unless Thread.current == here

        attempts += 1
        provision_there.call if attempts == 1
      end
      User.set_callback(:validation, :before, hook, prepend: true)

      assert_raises(ActiveRecord::RecordInvalid) do
        User.transaction { @here.ensure_user! }
      ensure
        User.skip_callback(:validation, :before, hook)
      end
      assert_equal 1, attempts
      assert_nil @here.reload.user
    end
  end

  context "a forget and an MCP consent for the same tenant" do
    setup do
      @login = login(EMAIL)
      @other = tenant
      member(@other, @login)
      member(@tenant, @login, person: @leaver)
      @salt = @login.authenticatable_salt
    end

    should "refuse a consent that waited on the forget" do
      _, refused = in_order(forget, lambda do
        consent(@login, @salt)
      rescue Mcp::RequestCredentials::Replaced => error
        error
      end)

      assert_instance_of Mcp::RequestCredentials::Replaced, refused
      assert_empty Mcp::AccessGrant.where(tenant_id: @tenant.id)
    end

    should "revoke a grant consented before the forget" do
      in_order(-> { consent(@login, @salt) }, forget)

      assert_equal 1, Mcp::AccessGrant.where(tenant_id: @tenant.id).count
      assert_empty Mcp::AccessGrant.where(tenant_id: @tenant.id, revoked_at: nil)
      assert @login.reload.valid_password?("old-password-1")
    end
  end

  context "a forget and an MCP token refresh" do
    setup do
      @login = login(EMAIL)
      @other = tenant
      member(@other, @login)
      member(@tenant, @login, person: @leaver)
      @issued = token(@login, @tenant)
    end

    should "refuse a refresh that waited on the forget" do
      _, refused = in_order(forget, lambda do
        refresh(@issued)
      rescue Doorkeeper::Errors::InvalidGrantReuse => error
        error
      end)

      assert_instance_of Doorkeeper::Errors::InvalidGrantReuse, refused
      assert_empty live_tokens(@tenant)
    end

    should "revoke a token refreshed before the forget" do
      in_order(-> { refresh(@issued) }, forget)

      assert_empty live_tokens(@tenant)
      assert @login.reload.valid_password?("old-password-1")
    end
  end

  should "commit each leaver's erase before the next one starts" do
    logins = [ member(@tenant, login(EMAIL), person: @leaver), member(@tenant, login("second@example.com"), person: leaver(@tenant, "hb-2")) ]
      .map(&:user_id)
    forgetting = OrgGraph::Forgetting.new(@tenant, hris: nil)
    erase_identifiers = forgetting.method(:erase_identifiers)
    probes = []
    lockable = self.class.method(:lockable?)
    forgetting.define_singleton_method(:erase_identifiers) do |person, locked|
      erase_identifiers.call(person, locked)
      mine = locked.map(&:id)
      probes << { mine: mine.map(&lockable), earlier: (logins - mine).map(&lockable) }
    end

    assert_equal 2, forgetting.forget_due(on: TODAY).count
    assert_equal [ false ], probes.first[:mine], "the probe sees the lock an erase holds"
    assert_equal({ mine: [ false ], earlier: [ true ] }, probes.last, "the first erase committed before the second")
  end

  # Whether another connection can take the login's credentials lock at once.
  def self.lockable?(id)
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |connection|
        connection.transaction { User.lock("#{User::CREDENTIALS_LOCK} NOWAIT").where(id:).pick(:id) }
        true
      end
    rescue ActiveRecord::LockWaitTimeout
      false
    end.value
  end

  private

  def tenant
    create(:tenant).tap do |tenant|
      @tenants << tenant
      ActsAsTenant.with_tenant(tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
        admin = create(:tenant_user, tenant:, role: :admin)
        @users << admin.user
      end
    end
  end

  def leaver(tenant, external_id)
    ActsAsTenant.with_tenant(tenant) do
      person = create(:person, tenant:, hris_source: "hibob", external_id:, name: "Pat Example #{external_id}")
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.sync_person(person.id, **PROVENANCE, employment_status: "employed")
      handler.sync_person(person.id, **PROVENANCE, employment_status: "left", left_on: "2026-10-01")
      person
    end
  end

  def as_tenant(&write) = -> { ActsAsTenant.with_tenant(@tenant, &write) }

  def login(email)
    create(:user, email:, password: "old-password-1", password_confirmation: "old-password-1").tap { @users << it }
  end

  def issue(tenant, account, person)
    ActsAsTenant.with_tenant(tenant) do
      HrisSyncIssue.record_login_address(user_id: account.id, person_id: person.id, provider: "hibob", today: TODAY)
    end
  end

  def login_issues = HrisSyncIssue.unscoped.where(kind: "login_address")

  def member(tenant, account, **attributes)
    ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, user: account, **attributes) }
  end

  def forget(person = @leaver, tenant: @tenant)
    lambda do
      admin = ActsAsTenant.with_tenant(tenant) { TenantUser.find_by!(role: "admin", person_id: nil) }
      requested_by = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
      OrgGraph::Forgetting.new(tenant, hris: nil).forget(person.id, requested_by:, on: TODAY)
    end
  end

  def google_auth
    OmniAuth::AuthHash.new(provider: "google_oauth2", uid: "uid-colleague",
                           info: { email: EMAIL, email_verified: true }, extra: { raw_info: { email_verified: true } })
  end

  def token(account, tenant)
    Mcp::AccessToken.create!(application: @client, resource_owner_id: account.id, tenant_id: tenant.id, scopes: "read",
                             expires_in: 3600, use_refresh_token: true)
  end

  # The insert a Doorkeeper refresh makes, which revokes the old token on first use.
  def refresh(issued)
    Mcp::AccessToken.create!(application: @client, resource_owner_id: issued.resource_owner_id, tenant_id: issued.tenant_id,
                             scopes: "read", expires_in: 3600, use_refresh_token: true, previous_refresh_token: issued.refresh_token)
  end

  # The insert a consent makes, with the salt its session held when it began.
  def consent(account, salt)
    Mcp::RequestCredentials.set(session_salt: salt) do
      Mcp::AccessGrant.create!(application: @client, resource_owner_id: account.id, tenant_id: @tenant.id, scopes: "read",
                               expires_in: 600, redirect_uri: @client.redirect_uri)
    end
  end

  def live_tokens(tenant)
    Mcp::AccessToken.where(tenant_id: tenant.id).where("revoked_at IS NULL OR revoked_at > ?", Time.current)
  end

  def mcp_credentials(account, tenant)
    grant = Mcp::RequestCredentials.set(session_salt: account.authenticatable_salt) do
      Mcp::AccessGrant.create!(application: @client, resource_owner_id: account.id, tenant_id: tenant.id, scopes: "read",
                               expires_in: 600, redirect_uri: @client.redirect_uri)
    end
    LiveCredentials.new(token(account, tenant), grant)
  end

  # Whether a login's token or grant in one tenant still works.
  LiveCredentials = Struct.new(:token, :grant) do
    def any? = [ token, grant ].map(&:reload).any? { !it.revoked? }
  end

  def erase_tenants(tenants)
    return if tenants.empty?

    connection = ActiveRecord::Base.connection
    ids = tenants.map(&:id)
    tenants.each do |tenant|
      streams = connection.quote("tenant-#{tenant.id}/%")
      connection.execute(<<~SQL)
        WITH linked AS (SELECT event_id FROM event_store_events_in_streams WHERE stream LIKE #{streams}),
             unlinked AS (DELETE FROM event_store_events_in_streams WHERE event_id IN (SELECT event_id FROM linked))
        DELETE FROM event_store_events WHERE event_id IN (SELECT event_id FROM linked)
      SQL
    end
    users = @users.map(&:id) + TenantUser.unscoped.where(tenant_id: ids).pluck(:user_id) + User.where(email: EMAIL).pluck(:id)
    scoped = connection.tables.select { connection.column_exists?(it, :tenant_id) }
    5.times do
      scoped = scoped.reject do |table|
        connection.execute(Tenant.sanitize_sql_array([ "DELETE FROM #{connection.quote_table_name(table)} WHERE tenant_id IN (?)", ids ]))
      rescue ActiveRecord::InvalidForeignKey
        false
      end
    end
    notifications = Noticed::Notification.where(recipient_type: "User", recipient_id: users.compact)
    event_ids = notifications.pluck(:event_id)
    notifications.delete_all
    Noticed::Event.where(id: event_ids).or(Noticed::Event.where("params->>'tenant_id' IN (?)", ids)).delete_all
    User.where(id: users.compact).delete_all
    Tenant.where(id: ids).delete_all
  end

  # Runs `first` on its own connection to its commit point and holds it there
  # while `second` starts on another, until `second` waits on a lock. Then
  # commits `first` and returns both results once `second` finishes.
  def in_order(first_write, second_write)
    started = Queue.new
    finish = Queue.new
    holder = Thread.new do
      on_another_connection do |connection|
        connection.transaction do
          first_write.call
        ensure
          started << true
          finish.pop
        end
      end
    end
    unless started.pop(timeout: 15)
      holder.join unless holder.alive?
      flunk "the first write never reached its commit point"
    end

    pids = Queue.new
    follower = Thread.new { on_another_connection { |connection| pids << backend_pid(connection); second_write.call } }
    assert_waiting(pids, follower)
    finish << true
    [ holder.value, follower.value ]
  ensure
    finish << true
    [ holder, follower ].compact.each { it.join(30) || it.kill }
  end

  def backend_pid(connection) = connection.select_value("SELECT pg_backend_pid()")

  # Polls until the worker's backend waits on a lock, so the test proves
  # contention rather than a worker that simply hadn't started.
  def assert_waiting(pids, worker, within: 15)
    pid = pids.pop(timeout: within) or flunk "the worker never reported its connection"
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + within
    waiting = User.sanitize_sql_array([ "SELECT 1 FROM pg_locks WHERE pid = ? AND NOT granted", pid ])
    until User.uncached { User.connection.select_value(waiting) }
      flunk "the worker finished without waiting" unless worker.alive?
      flunk "the worker never waited for a lock" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
  end

  # A deadlock raises within a second; a lock nobody releases fails the test after 15.
  def on_another_connection
    ActiveRecord::Base.connection_pool.with_connection do |connection|
      connection.execute("SET lock_timeout = '15s'")
      yield connection
    ensure
      connection.execute("RESET lock_timeout")
    end
  end
end
