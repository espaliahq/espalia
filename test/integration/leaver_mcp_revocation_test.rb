# frozen_string_literal: true

require "test_helper"

# Every writer that takes a person out of admission ends their MCP access at
# once, and taking them back never revives a token from before.
class LeaverMcpRevocationTest < ActionDispatch::IntegrationTest
  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze

  setup do
    @client = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
  end

  teardown { ActsAsTenant.current_tenant = nil }

  context "a person saved as having left" do
    setup do
      @tenant = create(:tenant)
      @person = in_tenant { create(:person, tenant: @tenant, email: "pat@example.com") }
      @account = member(create(:user, email: "pat@example.com"), person: @person)
      @bystander = member(create(:user, email: "pat+x@example.com"), person: nil)
    end

    should "end their token at once, and keep it ended once they return" do
      token = token_for(@account)

      in_tenant { @person.update!(status: "inactive") }
      assert_predicate token.reload, :revoked?

      in_tenant { @person.update!(status: "active") }
      assert_predicate token.reload, :revoked?
      assert_not_predicate token_for(@account), :revoked?
    end

    should "end the token of a login with no person that carries their address" do
      stray = member(create(:user, email: "other@example.com"), person: nil)
      stray.update_columns(email: "Pat@Example.com")
      token = token_for(stray)
      bystander = token_for(@bystander)

      in_tenant { @person.update!(status: "inactive") }

      assert_predicate token.reload, :revoked?
      assert_not_predicate bystander.reload, :revoked?
    end

    should "end on their return a token that outlived their leaving" do
      @person.update_columns(status: "inactive")
      survivor = token_for(@account)

      in_tenant { @person.update!(status: "active") }

      assert_predicate survivor.reload, :revoked?
    end

    should "leave tokens alone on a save that keeps them admitted" do
      token = token_for(@account)

      in_tenant { @person.update!(name: "Pat Renamed") }

      assert_not_predicate token.reload, :revoked?
    end

    should "end the token of a login with no person when a leaver is created with its address" do
      token = token_for(member(create(:user, email: "gone@example.com"), person: nil))

      in_tenant { create(:person, tenant: @tenant, email: "gone@example.com", status: "inactive") }

      assert_predicate token.reload, :revoked?
    end

    should "leave alone the token of a login with no person when an arrival is created with its address" do
      token = token_for(member(create(:user, email: "new@example.com"), person: nil))

      in_tenant { create(:person, tenant: @tenant, email: "new@example.com", status: "active") }

      assert_not_predicate token.reload, :revoked?
    end

    should "end the token of a login with no person when a leaver's address moves onto it" do
      stray = token_for(member(create(:user, email: "pat.new@example.com"), person: nil))
      @person.update_columns(status: "inactive")

      in_tenant { @person.update!(email: "pat.new@example.com") }

      assert_predicate stray.reload, :revoked?
    end

    should "write nothing on a second revocation" do
      token = token_for(@account)
      in_tenant { @person.update!(status: "inactive") }
      revoked_at = token.reload.revoked_at

      travel 1.minute do
        ActiveRecord::Base.transaction { in_tenant { @person.end_mcp_access_of_logins! } }
      end

      assert_equal revoked_at, token.reload.revoked_at
    end
  end

  context "the Org Graph, in a tenant it projects" do
    setup do
      @tenant = create(:tenant)
      in_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
        @person = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-1", email: "sam@example.com")
      end
      @tenant.update_columns(org_graph_people_projected_at: Time.current)
      @account = member(create(:user, email: "sam@example.com"), person: @person)
    end

    should "end the token on a leaving, inside the transaction that records it" do
      employ
      token = token_for(@account)
      depth = nil
      outer = ActiveRecord::Base.connection.open_transactions
      original = Person.instance_method(:end_mcp_access_of_logins!)
      Person.define_method(:end_mcp_access_of_logins!) do |*args|
        depth = ActiveRecord::Base.connection.open_transactions
        original.bind_call(self, *args)
      end

      sync_person("left", left_on: "2026-10-01")

      assert_operator depth, :>, outer
      assert_predicate token.reload, :revoked?
      assert_equal "inactive", @person.reload.status
    ensure
      Person.define_method(:end_mcp_access_of_logins!, original) if original
    end

    should "read the person's logins before the projection writes their status" do
      employ
      token = token_for(@account)
      event = OrgGraph::Events::PersonLeft.new(data: { person_id: @person.id, **PROVENANCE }, metadata: { tenant_id: @tenant.id })

      ActiveRecord::Base.transaction { OrgGraph::SyncHandlers::LeaverMcpAccess.new.call(event) }

      assert_equal "active", @person.reload.status
      assert_predicate token.reload, :revoked?
    end

    should "end the token on the sync's date when the provider dates the leaving later" do
      employ
      token = token_for(@account)

      sync_person("left", left_on: "2026-11-20")

      assert_predicate token.reload, :revoked?
      assert_equal "inactive", @person.reload.status
      stream = in_tenant { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person.id)).to_a }
      assert_equal PROVENANCE[:effective_on], stream.grep(OrgGraph::Events::PersonLeft).last.data[:effective_on]
      assert_equal "2026-11-20", stream.grep(OrgGraph::Events::UpcomingLeavingDateRecorded).last.data[:left_on]
    end

    should "end the token of a person first recorded as already gone" do
      token = token_for(@account)

      in_tenant do
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .record_person(@person.id, **PROVENANCE, employment_status: "left")
      end

      assert_predicate token.reload, :revoked?
    end

    should "end on their return a token that outlived their leaving" do
      employ
      sync_person("left", left_on: "2026-10-01")
      survivor = token_for(@account)

      sync_person("employed", effective_on: "2026-11-15")

      assert_equal "active", @person.reload.status
      assert_predicate survivor.reload, :revoked?
    end

    should "end nothing in a tenant whose people it doesn't project" do
      employ
      token = token_for(@account)
      @tenant.update_columns(org_graph_people_projected_at: nil)

      sync_person("left", left_on: "2026-10-01")

      assert_equal "active", @person.reload.status
      assert_not_predicate token.reload, :revoked?
    end

    should "end nothing on a rebuild" do
      employ
      sync_person("left", left_on: "2026-10-01")
      sync_person("employed", effective_on: "2026-11-15")
      token = token_for(@account)

      OrgGraph::Projections::PeopleColumns.reset!(tenant: @tenant)
      Projections::Replayer.replay(projection_class: OrgGraph::Projections::PeopleColumns, tenant: @tenant)

      assert_equal "active", @person.reload.status
      assert_not_predicate token.reload, :revoked?
    end
  end

  context "the HiBob sync in a tenant the Org Graph projects" do
    setup do
      @tenant = create(:tenant, :with_hibob_config)
      in_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2020-01-01")
      end
      @employees = JSON.parse(Rails.root.join("test/fixtures/files/hibob/people_search_response.json").read)["employees"]
      sync(@employees)
      assert_predicate @tenant.reload, :org_graph_people_projected?
      assert_predicate @tenant, :person_development_fed?
      @person = in_tenant { Person.find_by!(external_id: "bob-001") }
      @account = member(create(:user, email: @person.email), person: @person)
      @token = token_for(@account)
    end

    should "end the token of a person it reads as inactive, and keep it ended when it takes them back" do
      sync(@employees.map { it["id"] == "bob-001" ? it.merge("isActive" => false) : it })
      assert_equal "inactive", @person.reload.status
      assert_predicate @token.reload, :revoked?

      sync(@employees)
      assert_equal "active", @person.reload.status
      assert_predicate @token.reload, :revoked?
    end

    should "end the token of a person it no longer returns" do
      sync(@employees.reject { it["id"] == "bob-001" })

      assert_equal "inactive", @person.reload.status
      assert_predicate @token.reload, :revoked?
    end
  end

  context "someone an admin marks as left in Espalia (#700)" do
    setup do
      @tenant = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current,
                                                    person_development_fed_at: Time.current)
      @person = in_tenant { create(:person, tenant: @tenant, email: "alice@example.com") }
      @account = member(create(:user, email: "alice@example.com"), person: @person)
      @admin = in_tenant { create(:tenant_user, tenant: @tenant, role: :admin, person: create(:person, tenant: @tenant)) }
    end

    should "end their token and that of a login with no person carrying their address, and no one else's" do
      token = token_for(@account)
      stray_login = member(create(:user, email: "stray@example.com"), person: nil)
      stray_login.update_columns(email: "Alice@Example.com")
      stray = token_for(stray_login)
      bystander = token_for(member(create(:user, email: "alice+x@example.com"), person: nil))

      record(Operations::OrgGraph::RecordLeaving)

      assert_equal "inactive", @person.reload.status
      assert_equal [ true, true, false ], [ token, stray, bystander ].map { it.reload.revoked? }
    end

    should "give back no token when they are marked as returned, and end one that outlived the leaving" do
      token = token_for(@account)
      record(Operations::OrgGraph::RecordLeaving)
      survivor = token_for(@account)

      record(Operations::OrgGraph::RecordReturn)

      assert_equal "active", @person.reload.status
      assert_equal [ true, true ], [ token, survivor ].map { it.reload.revoked? }
      assert_not_predicate token_for(@account), :revoked?
    end

    should "keep the access given since a return when the return's date is corrected" do
      today = in_tenant { Tenant.today }
      record(Operations::OrgGraph::RecordLeaving, effective_on: (today - 10).iso8601)
      record(Operations::OrgGraph::RecordReturn, effective_on: (today - 5).iso8601)
      token = token_for(@account)

      assert record(Operations::OrgGraph::CorrectReturn, effective_on: (today - 3).iso8601, current_returned_on: (today - 5).iso8601)[:changed]

      assert_not_predicate token.reload, :revoked?
    end

    should "undo a leaving marked today by a return marked today, recorded for tomorrow, without restoring access" do
      token = token_for(@account)
      today = @tenant.today
      left = record(Operations::OrgGraph::RecordLeaving)

      returned = record(Operations::OrgGraph::RecordReturn)

      assert_equal [ today.iso8601, (today + 1).iso8601 ], [ left, returned ].map { it[:effective_on] }
      assert_equal "active", @person.reload.status
      assert_predicate token.reload, :revoked?
      context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
      started = [ today, today + 1 ].map do |day|
        in_tenant do
          snapshot = OrgGraph::AsOf.new(context:, date: day).call
          assert_includes snapshot.people.map(&:id), @person.id
          assert_not_includes snapshot.left_ids, @person.id
          OrgGraph::PersonProfile.new(@person, today: day).employment.find { it.fact == "started" }&.since
        end
      end
      assert started.all?(&:present?), "the drawer shows a start date today and tomorrow"
      assert_equal 1, started.uniq.size, "the drawer shows one unbroken spell, today and tomorrow"
      assert_equal %w[PersonLeft PersonReturned], status_activity
    end

    should "end access again the same day after a same-day return, and let them return once more" do
      today = @tenant.today
      record(Operations::OrgGraph::RecordLeaving)
      record(Operations::OrgGraph::RecordReturn)
      token = token_for(@account)

      left = record(Operations::OrgGraph::RecordLeaving)

      assert_equal today.iso8601, left[:effective_on]
      assert_equal "inactive", @person.reload.status
      assert_predicate token.reload, :revoked?
      context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
      tomorrow = in_tenant { OrgGraph::AsOf.new(context:, date: today + 1).call }
      assert_includes tomorrow.left_ids, @person.id
      assert_not_includes tomorrow.people.map(&:id), @person.id
      assert_equal %w[PersonLeft PersonReturned PersonLeft], status_activity

      assert_equal (today + 1).iso8601, record(Operations::OrgGraph::RecordReturn)[:effective_on]
      assert_equal "active", @person.reload.status
      assert_includes in_tenant { OrgGraph::AsOf.new(context:, date: today + 1).call }.people.map(&:id), @person.id
      assert_equal %w[PersonLeft PersonReturned PersonLeft PersonReturned], status_activity
    end

    should "wait for approval in the app when an MCP client marks someone, either way" do
      writer = Mcp::AccessToken.create!(application: @client, resource_owner_id: @admin.user.id, tenant_id: @tenant.id,
                                        scopes: "read write", expires_in: 3600)
      %w[org_graph_record_leaving org_graph_record_return].each do |tool|
        assert_difference -> { Mcp::PendingApproval.count }, 1 do
          post mcp_server_path, params: { jsonrpc: "2.0", id: 1, method: "tools/call",
                                           params: { name: tool, arguments: { person_id: @person.id } } }.to_json,
                                headers: { "Content-Type" => "application/json", "Authorization" => "Bearer #{writer.token}" }
        end
        assert_match(/Approval required/, response.parsed_body.dig("result", "content", 0, "text"))
      end

      assert_equal "active", @person.reload.status
      assert_empty status_activity
    end

    should "let the HRIS overrule the leaving once a sync adopts their row and says they're employed" do
      in_tenant do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
      end
      token = token_for(@account)
      record(Operations::OrgGraph::RecordLeaving)

      sync(JSON.parse(Rails.root.join("test/fixtures/files/hibob/people_search_response.json").read)["employees"])

      assert_equal [ "bob-001", "active" ], @person.reload.values_at(:external_id, :status)
      returned = in_tenant do
        Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@person.id))
             .of_type([ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ]).to_a.last
      end
      assert_instance_of OrgGraph::Events::PersonReturned, returned
      assert_equal "hibob", returned.data[:provider]
      assert_predicate token.reload, :revoked?
    end
  end

  private

  def in_tenant(&) = ActsAsTenant.with_tenant(@tenant, &)

  def member(account, person:)
    in_tenant { create(:tenant_user, tenant: @tenant, user: account, person:) }
    account
  end

  def token_for(account)
    Mcp::AccessToken.create!(application: @client, resource_owner_id: account.id, tenant_id: @tenant.id, scopes: "read", expires_in: 3600)
  end

  def status_activity
    in_tenant { OrgUnitActivity.where(unit_id: nil, subject: "status:#{@person.id}").order(:position).pluck(:event_type) }
  end

  def employ = sync_person("employed")

  def record(operation, **params)
    context = AuthorizationContext.new(user: @admin.user, tenant_user: @admin, person: @admin.person)
    in_tenant { operation.call(context:, params: { person_id: @person.id, **params }) }
  end

  def sync_person(status, effective_on: PROVENANCE[:effective_on], **dates)
    in_tenant do
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .sync_person(@person.id, **PROVENANCE, effective_on:, employment_status: status, **dates)
    end
  end

  def sync(employees)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    client = Minitest::Mock.new
    client.expect(:search_people, employees, show_inactive: true)
    hand_in(adapter, client)
    in_tenant { adapter.sync_people }
  end
end
