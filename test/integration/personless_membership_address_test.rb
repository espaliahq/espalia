# frozen_string_literal: true

require "test_helper"

# A login with no person doesn't outlive the address that tied it to someone:
# when a person's address changes, admitted or not, each membership with no
# person whose login carries the old address ends, whichever writer changed it.
class PersonlessMembershipAddressTest < ActionDispatch::IntegrationTest
  PASSWORD = "password123"
  OLD = "alice@example.com"
  NEW = "alice.after@example.com"

  setup do
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  context "a person saved with a new address" do
    setup do
      @tenant = create(:tenant)
      @person = in_tenant { create(:person, tenant: @tenant, email: OLD, status: "inactive") }
      stray
    end

    should "end the membership of a login with no person that carries the old one" do
      in_tenant { @person.update!(email: NEW) }

      assert_stray_ended
    end

    should "use the old address when the leaving and the new address are one save" do
      in_tenant { @person.update_columns(status: "active") }

      in_tenant { @person.update!(status: "inactive", email: NEW) }

      assert_stray_ended
    end

    should "end it while the person is still admitted" do
      in_tenant { @person.update_columns(status: "active") }

      in_tenant { @person.update!(email: NEW) }

      assert_stray_ended
    end

    should "leave a linked login's membership alone and move the login with the address" do
      @membership.destroy!
      @stray.update_columns(email: "someone.else@example.com")
      in_tenant { @person.update_columns(status: "active") }
      own = create(:user, email: OLD, password: PASSWORD)
      linked = member(own, person: @person)

      in_tenant { @person.update!(email: NEW) }

      assert_equal @person.id, linked.reload.person_id
      assert_nil linked.forgotten_at
      assert_equal NEW, own.reload.email
      assert own.admitted_to?(@tenant)
    end

    should "keep the password and address of a login still a member elsewhere, refused here only" do
      elsewhere = create(:tenant)
      ActsAsTenant.with_tenant(elsewhere) { create(:tenant_user, tenant: elsewhere, user: @stray) }

      in_tenant { @person.update!(email: NEW) }

      assert_not_nil TenantUser.unscoped.find(@membership.id).forgotten_at
      assert_equal OLD, @stray.reload.email
      assert @stray.valid_password?(PASSWORD)
      assert_not @stray.admitted_to?(@tenant)
      assert_predicate @token.reload, :revoked?
    end

    should "record that the tenant has no admin when the login was its only one, and save all the same" do
      @membership.update_columns(role: "admin")
      member(create(:user), person: nil)

      in_tenant { @person.update!(email: NEW) }

      assert_equal NEW, @person.reload.email
      assert_stray_ended
      assert in_tenant { HrisSyncIssue.exists?(kind: "no_admin") }
    end

    should "record that the tenant's one remaining admin is its only one when the login was the other" do
      in_tenant { @person.update_columns(status: "active") }
      @membership.update_columns(role: "admin")
      member(create(:user), person: in_tenant { create(:person, tenant: @tenant) })
      ada = member(create(:user), person: in_tenant { create(:person, tenant: @tenant) })
      ada.update_columns(role: "admin")
      in_tenant { HrisSyncIssue.check_no_admin }
      assert_not in_tenant { HrisSyncIssue.exists?(kind: "one_admin") }

      in_tenant { @person.update!(email: NEW) }

      assert_stray_ended
      assert in_tenant { HrisSyncIssue.exists?(kind: "one_admin") }
    end

    should "clear the one-admin row when the login was that admin" do
      in_tenant { @person.update_columns(status: "active") }
      @membership.update_columns(role: "admin")
      member(create(:user), person: in_tenant { create(:person, tenant: @tenant) })
      in_tenant { HrisSyncIssue.check_no_admin }
      assert in_tenant { HrisSyncIssue.exists?(kind: "one_admin") }

      in_tenant { @person.update!(email: NEW) }

      assert_stray_ended
      assert_not in_tenant { HrisSyncIssue.exists?(kind: "one_admin") }
    end

    should "roll the save back when such a login appears after the locks were taken" do
      @person.define_singleton_method(:locked_logins) { |ids| User.where(id: ids).where.not(email: OLD).lock.order(:id).to_a }

      assert_raises(PersonlessMemberships::LoginAppeared) { in_tenant { @person.update!(email: NEW) } }

      assert_equal OLD, @person.reload.email
      assert_nil TenantUser.unscoped.find(@membership.id).forgotten_at
      assert_equal OLD, @stray.reload.email
    end

    should "roll the save back when such a membership appears between the first read and the locks" do
      @membership.destroy!
      appear = -> { @membership = member(@stray, person: nil) }
      @person.define_singleton_method(:locked_logins) { |ids| appear.call && super(ids) }

      assert_raises(PersonlessMemberships::LoginAppeared) { in_tenant { @person.update!(email: NEW) } }

      assert_equal OLD, @person.reload.email
      assert_not TenantUser.unscoped.exists?(@membership.id)
      assert_equal OLD, @stray.reload.email
    end

    should "roll the save back when a login with no person at the new address appears after the batch" do
      in_tenant { @person.update_columns(status: "active") }
      newcomer = create(:user, email: NEW)
      member(newcomer, person: nil)
      @person.define_singleton_method(:logins_reached_on_save) { [] }

      assert_raises(PersonlessMemberships::LoginAppeared) { in_tenant { @person.update!(status: "inactive", email: NEW) } }

      assert_equal [ OLD, "active" ], @person.reload.values_at(:email, :status)
      assert_nil TenantUser.unscoped.find(@membership.id).forgotten_at
    end

    should "lock each login it reaches in id order, and nothing else, when only the status changes" do
      own = create(:user, email: "alice.own@example.com")
      member(own, person: @person)
      in_tenant { @person.update_columns(status: "active") }

      locks = row_locks { in_tenant { @person.update!(status: "inactive") } }

      assert_equal [ @stray.id, own.id ].sort.map { [ "users", it ] }, locks
    end

    should "check a later call against no batch once the save that locked one has committed" do
      in_tenant { @person.update!(email: NEW) }
      newcomer = create(:user, email: NEW)
      member(newcomer, person: nil)
      token = Mcp::AccessToken.create!(application: @client, resource_owner_id: newcomer.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)

      in_tenant { Person.transaction { @person.end_mcp_access_of_logins! } }

      assert_predicate token.reload, :revoked?
    end

    context "with the query cache on" do
      setup do
        other = in_tenant { create(:person, tenant: @tenant, email: "someone.else@example.com") }
        @membership.update_columns(person_id: other.id)
      end

      should "see a membership unlinked after the save first read them" do
        unlink = -> { unlink_unseen(@membership) }
        @person.define_singleton_method(:locked_logins) { |ids| unlink.call && super(ids) }

        assert_raises(PersonlessMemberships::LoginAppeared) { ActiveRecord::Base.cache { in_tenant { @person.update!(email: NEW) } } }
      end

      should "see one unlinked between two calls that end them" do
        assert_raises(PersonlessMemberships::LoginAppeared) do
          ActiveRecord::Base.cache do
            Person.transaction do
              PersonlessMemberships.new(@tenant).end!(OLD, [])
              unlink_unseen(@membership)
              PersonlessMemberships.new(@tenant).end!(OLD, [])
            end
          end
        end
      end

      should "see one unlinked between two calls that end a person's MCP access" do
        assert_raises(PersonlessMemberships::LoginAppeared) do
          ActiveRecord::Base.cache do
            in_tenant do
              Person.transaction do
                @person.end_mcp_access_of_logins!([])
                unlink_unseen(@membership)
                @person.end_mcp_access_of_logins!([])
              end
            end
          end
        end
      end
    end

    should "refuse to end them outside a transaction, where the locks would end at once" do
      assert_raises(User::NoTransaction) { PersonlessMemberships.new(@tenant).end!(OLD, [ @stray ]) }

      assert_nil TenantUser.unscoped.find(@membership.id).forgotten_at
    end

    should "take the grants lock only when such a membership exists" do
      assert_no_grants_lock { in_tenant { @person.update!(name: "Alice Renamed") } }

      @membership.destroy!
      assert_no_grants_lock { in_tenant { @person.update!(email: NEW) } }
    end

    should "write the moved login's address before it takes the grants lock" do
      own = create(:user, email: "alice.own@example.com")
      member(own, person: @person)
      @stray.update_columns(email: OLD.upcase)
      own.update_columns(email: OLD)
      statements = []
      log = ->(*, payload) { statements << [ payload[:sql], Array(payload[:type_casted_binds]) ] }

      ActiveSupport::Notifications.subscribed(log, "sql.active_record") { in_tenant { @person.update!(email: NEW) } }

      move = statements.index { |sql, binds| sql.start_with?('UPDATE "users"') && binds.include?(NEW) }
      grants = statements.index { |sql, _| grants_lock?(sql) }
      assert move && grants, "expected both the address write and the grants lock"
      assert_operator move, :<, grants
      assert_stray_ended
      assert_equal NEW, own.reload.email
    end

    should "take the grants lock when the address changes over such a membership" do
      assert_operator grants_locks { in_tenant { @person.update!(email: NEW) } }, :>, 0
    end
  end

  context "a linked login moving off an address a leaver holds in another tenant" do
    setup do
      @tenant = create(:tenant)
      @left = create(:tenant)
      @person = in_tenant { create(:person, tenant: @tenant, email: OLD) }
      @login = create(:user, email: OLD, password: PASSWORD)
      member(@login, person: @person)
      ActsAsTenant.with_tenant(@left) { create(:person, tenant: @left, email: OLD, status: "inactive") }
      @refused = ActsAsTenant.with_tenant(@left) { create(:tenant_user, tenant: @left, user: @login, person: nil, role: "admin") }
    end

    should "end its membership with no person there, so the move doesn't admit it again" do
      in_tenant { @person.update!(email: NEW) }

      assert_equal NEW, @login.reload.email
      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
      assert_not @login.admitted_to?(@left)
      assert @login.admitted_to?(@tenant)
    end

    should "record that the tenant it left has no admin when it was the only one" do
      ActsAsTenant.with_tenant(@left) { create(:tenant_user, tenant: @left, user: create(:user), person: create(:person, tenant: @left)) }

      in_tenant { @person.update!(email: NEW) }

      assert ActsAsTenant.with_tenant(@left) { HrisSyncIssue.exists?(kind: "no_admin") }
    end

    should "leave a membership with no person alone where no leaver holds the old address" do
      invited = create(:tenant)
      membership = ActsAsTenant.with_tenant(invited) { create(:tenant_user, tenant: invited, user: @login, person: nil) }

      in_tenant { @person.update!(email: NEW) }

      assert_nil TenantUser.unscoped.find(membership.id).forgotten_at
      assert @login.reload.admitted_to?(invited)
    end

    should "end a member's membership there the same way" do
      @refused.update_columns(role: "member")

      in_tenant { @person.update!(email: NEW) }

      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
      assert_not @login.reload.admitted_to?(@left)
    end

    should "give the login no way into the tenant it left, and no person there, once it signs in at the new address" do
      in_tenant { @person.update!(email: NEW) }
      @login.reload.update!(password: PASSWORD, password_confirmation: PASSWORD)

      assert_no_difference -> { Person.unscoped.where(tenant: @left).count } do
        post user_session_path, params: { user: { email: NEW, password: PASSWORD } }
        post users_tenant_switch_path, params: { tenant_id: @left.id }
        get root_path
      end
      assert_not @login.admitted_to?(@left)
      assert_nil TenantUser.unscoped.find(@refused.id).user_id
    end

    should "end it when the address repair moves the login" do
      in_tenant { @person.update_columns(email: NEW) }

      assert_equal :followed, LoginAddressRepair.new(write: true).call([ @login.id ]).sole.outcome

      assert_equal NEW, @login.reload.email
      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
      assert_not @login.admitted_to?(@left)
    end

    should "end it when the address repair clears the login" do
      @refused.update_columns(role: "member")
      create(:user, email: NEW)
      in_tenant { @person.update_columns(email: NEW) }

      assert_equal :cleared, LoginAddressRepair.new(write: true).call([ @login.id ]).sole.outcome

      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
      assert_not @login.reload.admitted_to?(@left)
    end

    should "end the membership the repair's own unlink leaves with no person where a leaver holds the old address" do
      @refused.destroy!
      create(:user, email: NEW)
      in_tenant { @person.update_columns(email: NEW) }
      in_tenant { create(:person, tenant: @tenant, email: OLD, status: "inactive") }
      linked = TenantUser.unscoped.find_by!(user_id: @login.id, tenant_id: @tenant.id)

      assert_equal :cleared, LoginAddressRepair.new(write: true).call([ @login.id ]).sole.outcome

      assert_not_nil TenantUser.unscoped.find(linked.id).forgotten_at
      assert_not @login.reload.admitted_to?(@tenant)
    end

    should "end nothing there when the login can't move" do
      create(:user, email: NEW)

      in_tenant { @person.update!(email: NEW) }

      assert_equal OLD, @login.reload.email
      assert_nil TenantUser.unscoped.find(@refused.id).forgotten_at
      assert_not @login.admitted_to?(@left)
    end

    should "write the address before any grants lock, then take them in tenant id order" do
      first = create(:tenant, id: "00000000-0000-7000-8000-000000000001")
      also_refused = refused_in(first)

      order = address_writes_and_grants_locks(first, @left, @tenant) { in_tenant { @person.update!(email: NEW) } }

      assert_equal [ :address, *[ first, @tenant, @left ].map(&:id).sort ], order
      assert_not_nil TenantUser.unscoped.find(also_refused.id).forgotten_at
      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
    end

    should "take the repair's unlink and ending locks together in tenant id order, after the address" do
      first = create(:tenant, id: "00000000-0000-7000-8000-000000000001")
      also_refused = refused_in(first)
      @refused.update_columns(role: "member")
      create(:user, email: NEW)
      in_tenant { @person.update_columns(email: NEW) }

      order = address_writes_and_grants_locks(first, @left, @tenant) do
        assert_equal :cleared, LoginAddressRepair.new(write: true).call([ @login.id ]).sole.outcome
      end

      assert_equal [ :address, *[ first, @tenant, @left ].map(&:id).sort ], order
      assert_not_nil TenantUser.unscoped.find(also_refused.id).forgotten_at
      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
    end

    should "catch a leaving committed after the move began but before the tenant's lock" do
      leaver = ActsAsTenant.with_tenant(@left) { Person.find_by!(email: OLD) }
      leaver.update_columns(status: "active")

      in_the_pass(-> { leaver.update_columns(status: "inactive") }) { in_tenant { @person.update!(email: NEW) } }

      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
    end

    should "leave alone a membership whose leaver returned before the tenant's lock" do
      leaver = ActsAsTenant.with_tenant(@left) { Person.find_by!(email: OLD) }

      in_the_pass(-> { leaver.update_columns(status: "active") }) { in_tenant { @person.update!(email: NEW) } }

      assert_nil TenantUser.unscoped.find(@refused.id).forgotten_at
      assert @login.reload.admitted_to?(@left)
    end

    should "catch a link undone after the address was read but before the tenant's lock" do
      colleague = ActsAsTenant.with_tenant(@left) { create(:person, tenant: @left, email: NEW) }
      @refused.update_columns(person_id: colleague.id)

      in_the_pass(-> { @refused.update_columns(person_id: nil) }) { in_tenant { @person.update!(email: NEW) } }

      assert_not_nil TenantUser.unscoped.find(@refused.id).forgotten_at
      assert_not @login.reload.admitted_to?(@left)
    end

    should "take the lock where the login is linked, and leave a membership still linked there alone" do
      colleague = ActsAsTenant.with_tenant(@left) { create(:person, tenant: @left, email: NEW) }
      @refused.update_columns(person_id: colleague.id)

      order = address_writes_and_grants_locks(@left) { in_tenant { @person.update!(email: NEW) } }

      assert_equal [ :address, @left.id ], order
      assert_equal colleague.id, @refused.reload.person_id
      assert_nil @refused.forgotten_at
      assert @login.reload.admitted_to?(@left)
    end

    should "take one grants lock, its own tenant's, for a login with one membership" do
      @refused.destroy!

      order = address_writes_and_grants_locks(@tenant) { in_tenant { @person.update!(email: NEW) } }

      assert_equal [ :address, @tenant.id ], order
      assert_equal NEW, @login.reload.email
    end

    should "end nothing when the address it's given is its own" do
      @login.replace_credentials!(email: OLD.upcase)

      assert_equal OLD, @login.reload.email
      assert_nil TenantUser.unscoped.find(@refused.id).forgotten_at
    end

    should "leave a membership linked to the leaver alone, and the login where it is" do
      leaver = ActsAsTenant.with_tenant(@left) { Person.find_by!(email: OLD) }
      @refused.update_columns(person_id: leaver.id)

      in_tenant { @person.update!(email: NEW) }

      assert_equal OLD, @login.reload.email
      assert_equal leaver.id, @refused.reload.person_id
      assert_nil @refused.forgotten_at
      assert_not @login.admitted_to?(@left)
    end
  end

  context "the HiBob sync in a tenant the Org Graph projects" do
    setup do
      @tenant = create(:tenant, :with_hibob_config)
      in_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2020-01-01")
      end
      sync(employees)
      assert @tenant.reload.org_graph_people_projected?
      stray
    end

    should "end the membership when the leaving and the new address come in one run" do
      sync(employees(isActive: false, email: NEW))

      assert_equal "inactive", in_tenant { Person.find_by!(external_id: "bob-001") }.status
      assert_stray_ended
    end

    should "end it when the address changes while the person is still active" do
      sync(employees(email: NEW))

      assert_equal "active", in_tenant { Person.find_by!(external_id: "bob-001") }.status
      assert_stray_ended
    end

    should "fail only that person's row when such a login appears after the locks" do
      result = with_login_appearing { sync(employees(email: NEW, others: { "title" => "Renamed" })) }

      assert_equal [ [ "bob-001", "PersonlessMemberships::LoginAppeared" ] ],
                   result[:errors].select { it.key?(:external_id) }.map { it.values_at(:external_id, :error) }
      assert_equal OLD, in_tenant { Person.find_by!(external_id: "bob-001") }.email
      assert_nil TenantUser.unscoped.find(@membership.id).forgotten_at
      assert_equal "Renamed", in_tenant { Person.find_by!(external_id: "bob-002") }.job_title
    end
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def stray
    @stray = create(:user, email: OLD, password: PASSWORD)
    @membership = member(@stray, person: nil)
    @token = Mcp::AccessToken.create!(application: @client, resource_owner_id: @stray.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end

  def member(account, person:)
    in_tenant { create(:tenant_user, tenant: @tenant, user: account, person:) }
  end

  def assert_stray_ended
    assert_not_nil TenantUser.unscoped.find(@membership.id).forgotten_at
    assert_not @stray.reload.admitted_to?(@tenant)
    assert_predicate @token.reload, :revoked?

    post user_session_path, params: { user: { email: OLD, password: PASSWORD } }
    get root_path
    assert_redirected_to new_user_session_path

    post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "initialize" }.to_json,
                          headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{@token.token}" }
    assert_response :unauthorized
  end

  def refused_in(tenant)
    ActsAsTenant.with_tenant(tenant) do
      create(:person, tenant:, email: OLD, status: "inactive")
      create(:tenant_user, tenant:, user: @login, person: nil)
    end
  end

  # Runs +change+ as the save's endings pass begins, once every address is written.
  def in_the_pass(change, &)
    endings = PersonlessMemberships::Endings.new
    endings.define_singleton_method(:run!) { change.call; super() }
    PersonlessMemberships::Endings.stub(:new, endings, &)
  end

  # Each write of a login's address as :address, and each grants lock as its
  # tenant's id, in order, with repeats of the same lock in a row taken once.
  def address_writes_and_grants_locks(*tenants, &)
    keys = tenants.to_h { [ "hashtextextended('#{EventStreamNaming.account_grants_stream(tenant: it)}'", it.id ] }
    order = []
    counter = lambda do |*, payload|
      sql = payload[:sql]
      step = sql.match?(/\AUPDATE "users" SET .*"email"/) ? :address : keys.find { |key, _| sql.include?(key) }&.last
      order << step if step && order.last != step
    end
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &)
    order
  end

  def grants_locks(&)
    count = 0
    counter = ->(*, payload) { count += 1 if grants_lock?(payload[:sql]) }
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &)
    count
  end

  def assert_no_grants_lock(&) = assert_equal(0, grants_locks(&))

  def grants_lock?(sql) = sql.include?("hashtextextended('#{EventStreamNaming.account_grants_stream(tenant: @tenant)}'")

  # Each row lock or advisory lock the block takes, in order, as [table, id].
  def row_locks(&)
    locks = []
    counter = lambda do |*, payload|
      sql = payload[:sql]
      next locks << [ "advisory", nil ] if sql.include?("pg_advisory")
      next unless sql.match?(/\bFOR (NO KEY |KEY )?(UPDATE|SHARE)\b/)

      table = sql[/FROM "(\w+)"/, 1]
      ids = Array(payload[:type_casted_binds]).grep(String)
      locks << [ table, ids.first ]
    end
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record", &)
    locks
  end

  # Written past Active Record, so its query cache can't learn of it, as it
  # can't of a commit from another connection.
  def unlink_unseen(membership)
    ActiveRecord::Base.lease_connection.raw_connection
      .exec_params("UPDATE tenant_users SET person_id = NULL WHERE id = $1", [ membership.id ])
  end

  def with_login_appearing(&)
    real = PersonlessMemberships.method(:new)
    appearing = lambda do |tenant|
      real.(tenant).tap { it.define_singleton_method(:end!) { |*, **| raise PersonlessMemberships::LoginAppeared } }
    end
    PersonlessMemberships.stub(:new, appearing, &)
  end

  def employees(others: {}, **alice)
    list = JSON.parse(Rails.root.join("test/fixtures/files/hibob/people_search_response.json").read)["employees"]
    list.each { it["id"] == "bob-001" ? it.merge!(alice.stringify_keys) : [ it["work"], it.dig("humanReadable", "work") ].compact.each { _1.merge!(others) } }
  end

  def sync(list)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    client = Minitest::Mock.new
    client.expect(:search_people, list, show_inactive: true)
    hand_in(adapter, client)
    in_tenant { adapter.sync_people }
  end
end
