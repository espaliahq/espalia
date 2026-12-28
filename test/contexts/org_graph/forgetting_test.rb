# frozen_string_literal: true

require "test_helper"
require_relative "../../support/advisory_lock_spy"
require_relative "../../support/rebuild_lock"

class OrgGraph::ForgettingTest < ActiveSupport::TestCase
  include AdvisoryLockSpy
  include RebuildLock
  PROVENANCE = { provider: "hibob", effective_on: "2026-11-01" }.freeze
  TODAY = Date.new(2033, 11, 13)

  # Stands in for the HRIS, holding whoever it still shows as employed.
  FakeHris = Struct.new(:active_external_ids)

  setup do
    @tenant = create(:tenant)
    ActsAsTenant.current_tenant = @tenant
    OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      .claim_facts(OrgGraph::StructureAggregate::FACTS, "hibob", effective_on: "2026-01-01")
    @leaver = leaver("hb-1", left_on: "2026-10-01")
    admin = create(:tenant_user, tenant: @tenant, role: :admin)
    @admin = AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil)
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  def leaver(external_id, left_on:)
    person = create(:person, tenant: @tenant, hris_source: "hibob", external_id:, name: "Pat Example #{external_id}")
    handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    handler.sync_person(person.id, **PROVENANCE, employment_status: "employed")
    handler.sync_person(person.id, provider: "hibob", effective_on: left_on, employment_status: "left", left_on:)
    person
  end

  def settings = TenantSettings::CommandHandler.new(Tenant.find(@tenant.id))

  def forgetting(active: [])
    OrgGraph::Forgetting.new(@tenant, hris: FakeHris.new(active))
  end

  def last_event(person)
    Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(person.id)).last
  end

  def notify(**params)
    Noticed::Event.create!(type: "FeedbackReceivedNotifier", params: { tenant_id: @tenant.id, **params })
  end

  should "share the structure's lock before it locks the tenant's row, and take the person's after" do
    taken = locks_taken { forgetting.forget(@leaver.id, requested_by: @admin, before_due: true) }

    structure = EventStreamNaming.org_structure_stream
    assert_equal [ [ structure, true ], [ :tenant_row, "SHARE" ] ], taken.first(2)
    assert_operator taken.index([ EventStreamNaming.person_stream(@leaver.id), false ]), :>, taken.index([ :tenant_row, "SHARE" ])
  end

  should "keep the address of a login refused elsewhere by a leaver holding it, taking no lock there" do
    login = create(:tenant_user, tenant: @tenant, person: @leaver, user: create(:user, email: @leaver.email)).user
    other = create(:tenant)
    refused = ActsAsTenant.with_tenant(other) do
      create(:person, tenant: other, email: @leaver.email, status: "inactive")
      create(:tenant_user, tenant: other, user: login, person: nil)
    end
    stream = "hashtextextended('#{EventStreamNaming.account_grants_stream(tenant: other)}'"
    locked_there = false
    spy = ->(*, payload) { locked_there ||= payload[:sql].include?(stream) }

    ActiveSupport::Notifications.subscribed(spy, "sql.active_record") do
      forgetting.forget(@leaver.id, requested_by: @admin, before_due: true)
    end

    assert @leaver.reload.forgotten?
    assert_equal refused.user_id, login.id
    assert_equal login.email, login.reload.email
    assert_nil refused.reload.forgotten_at
    assert_not locked_there
  end

  context "#forget_due" do
    should "skip and count each person refused while a table their forgetting feeds rebuilds, then forget them next run" do
      other = leaver("hb-2", left_on: "2026-10-01")

      report = while_rebuilding(@tenant, PersonDevelopment::Projections::EvidenceRequests) { forgetting.forget_due(on: TODAY) }

      assert_equal OrgGraph::Forgetting::Report.new(count: 0, person_ids: [], skipped: 2), report
      [ @leaver, other ].each do |person|
        assert_not person.reload.forgotten?
        assert_not_nil person.external_id
      end
      assert_equal 2, forgetting.forget_due(on: TODAY).count
    end

    should "leave no tenant-scoped query able to name or reach the person" do
      member = create(:tenant_user, tenant: @tenant, person: @leaver, slack_user_id: "U-EXAMPLE")
      name, email = @leaver.name, @leaver.email

      report = forgetting.forget_due(on: TODAY)

      assert_equal OrgGraph::Forgetting::Report.new(count: 1, person_ids: [ @leaver.id ]), report
      row = @leaver.reload
      assert_nil row.email
      assert_nil row.external_id
      assert_nil row.hris_raw_data
      assert_equal OrgGraph::Forgetting.digest(@tenant, "hibob", "hb-1"), row.forgotten_external_id_digest
      assert_equal "Former member", row.name
      assert Person.where("name = ? OR email = ?", name, email).none?
      assert TenantUser.where(id: member.id).none?
      assert TenantUser.joins(:user).where(users: { email: }).none?
      tombstone = TenantUser.unscoped.find(member.id)
      assert_nil tombstone.user_id
      assert_nil tombstone.person_id
      assert_nil tombstone.slack_user_id
      assert_instance_of OrgGraph::Events::PersonForgotten, last_event(@leaver)
      assert_equal({ reason: "retention", retention_years: 7, requested_by_id: nil },
        last_event(@leaver).data.slice(:reason, :retention_years, :requested_by_id))
      assert OrgLeaver.where(person_id: @leaver.id).none?
    end

    should "leave no held leaving date naming the person" do
      HrisSyncIssue.record_leaving_date_held(person_id: @leaver.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                             held_left_on: Date.new(2026, 10, 1), today: Date.new(2026, 11, 1))

      forgetting.forget_due(on: TODAY)

      assert HrisSyncIssue.unscoped.where(kind: "leaving_date_held").where(person_id: @leaver.id).none?
      assert_empty HrisSyncIssue.unscoped.where(kind: "leaving_date_held").where(tenant: @tenant)
    end

    should "leave no held return naming the person" do
      HrisSyncIssue.record_return_held(person_id: @leaver.id, provider: "hibob", hris_returned_on: Date.new(2026, 8, 15),
                                       held_left_on: Date.new(2026, 10, 1), today: Date.new(2026, 11, 1))

      forgetting.forget_due(on: TODAY)

      assert_empty HrisSyncIssue.unscoped.where(kind: "return_held").where(tenant: @tenant)
    end

    should "leave no unwritten leaving naming the person" do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 6, missing: 6, inactive: 0, employed: 10, people_digest: "d")
      HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ @leaver.id ], as_seen: HrisSyncIssue.leavings_held_seen)

      forgetting.forget_due(on: TODAY)

      assert HrisSyncIssue.unscoped.where(kind: "leaving_unwritten").where(person_id: @leaver.id).none?
    end

    should "take only the leavers whose period has ended" do
      recent = leaver("hb-2", left_on: "2030-01-01")

      assert_equal [ @leaver.id ], forgetting.forget_due(on: TODAY).person_ids
      assert_not recent.reload.forgotten?
    end

    should "spare a leaver the HRIS shows as employed or starting again" do
      assert_equal 0, forgetting(active: [ "hb-1" ]).forget_due(on: TODAY).count
      assert_not @leaver.reload.forgotten?
    end

    should "forget nobody when the HRIS can't be reached" do
      hris = Object.new
      def hris.active_external_ids = raise(Hris::Hibob::Errors::Error, "unreachable")

      assert_raises(Hris::Hibob::Errors::Error) { OrgGraph::Forgetting.new(@tenant, hris:).forget_due(on: TODAY) }
      assert_not @leaver.reload.forgotten?
    end

    should "forget nobody without the key" do
      ENV.stub(:[], ->(name) { name == "ORG_GRAPH_FORGETTING_KEY" ? nil : ENV.fetch(name, nil) }) do
        assert_raises(OrgGraph::Forgetting::KeyMissing) { forgetting.forget_due(on: TODAY) }
      end
      assert_not @leaver.reload.forgotten?
    end

    should "do nothing for someone already forgotten" do
      forgetting.forget_due(on: TODAY)

      assert_no_difference -> { Rails.configuration.event_store.read.stream(EventStreamNaming.person_stream(@leaver.id)).count } do
        assert_equal false, forgetting.send(:erase, @leaver.id, on: TODAY, reason: "retention")
      end
    end

    should "carry on past a person who can't be forgotten" do
      run = forgetting
      report = run.stub(:candidates, [ SecureRandom.uuid_v7, @leaver.id ]) { run.forget_due(on: TODAY) }

      assert_equal [ @leaver.id ], report.person_ids
      assert @leaver.reload.forgotten?
    end

    should "destroy their key in every plan at once, and no other" do
      plans = Array.new(2) { SecureRandom.uuid_v7 }
      theirs = plans.map { PlanKeyStore.person_identifier(@tenant.id, it, @leaver.id) }
      someone_elses = PlanKeyStore.person_identifier(@tenant.id, plans.first, create(:person, tenant: @tenant).id)
      plan_key = PlanKeyStore.plan_identifier(@tenant.id, plans.first)
      [ *theirs, someone_elses, plan_key ].each { PlanKeyStore.new.create(it) }

      forgetting.forget_due(on: TODAY)

      theirs.each { assert_nil PlanKeyStore.new.key_of(it) }
      assert PlanKeyStore.new.key_of(someone_elses)
      assert PlanKeyStore.new.key_of(plan_key)
      assert_raises(PlanKeyStore::Destroyed) do
        PlanKeyStore.new.create(PlanKeyStore.person_identifier(@tenant.id, SecureRandom.uuid_v7, @leaver.id))
      end
    end

    should "roll the person back whole when the last step fails" do
      member = create(:tenant_user, tenant: @tenant, person: @leaver)
      plan_key = PlanKeyStore.person_identifier(@tenant.id, SecureRandom.uuid_v7, @leaver.id)
      PlanKeyStore.new.create(plan_key)
      run = forgetting
      erase_identifiers = run.method(:erase_identifiers)
      failing = lambda do |*args|
        erase_identifiers.call(*args)
        raise ActiveRecord::StatementInvalid, "boom"
      end

      run.stub(:erase_identifiers, failing) { assert_equal 0, run.forget_due(on: TODAY).count }

      assert_not @leaver.reload.forgotten?
      assert_equal [ "Pat Example hb-1", "hb-1" ], [ @leaver.name, @leaver.external_id ]
      assert_equal [ @leaver.id, nil ], [ member.reload.person_id, member.forgotten_at ]
      assert_not_instance_of OrgGraph::Events::PersonForgotten, last_event(@leaver)
      assert OrgLeaver.where(person_id: @leaver.id).exists?
      assert PlanKeyStore.new.key_of(plan_key)
    end

    should "spare a leaver whose retention period grew after the run began" do
      run = forgetting
      due = run.dry_run(on: TODAY).person_ids
      settings.set_retention_period(10)

      report = run.stub(:candidates, due) { run.forget_due(on: TODAY) }

      assert_equal 0, report.count
      assert_not @leaver.reload.forgotten?
    end

    should "record the retention period in force when the person was forgotten" do
      settings.set_retention_period(6)

      forgetting.forget_due(on: TODAY)

      assert_equal 6, last_event(@leaver).data[:retention_years]
    end

    should "stop a scheduled run once the schedule is turned off" do
      second = leaver("hb-4", left_on: "2026-09-01")
      settings.enable_scheduled_forgetting { 2 }
      run = forgetting
      due = run.dry_run(on: TODAY).person_ids
      settings.disable_scheduled_forgetting

      report = run.stub(:candidates, due) { run.forget_due(on: TODAY, scheduled: true) }

      assert_equal 0, report.count
      assert_not second.reload.forgotten?
      assert_not @leaver.reload.forgotten?
    end

    should "stop a scheduled run that an admin turned off" do
      second = leaver("hb-4", left_on: "2026-09-01")
      settings.enable_scheduled_forgetting { 2 }
      run = forgetting
      due = run.dry_run(on: TODAY).person_ids
      TenantSettings::CommandHandler.new(Tenant.find(@tenant.id)).disable_scheduled_forgetting

      report = run.stub(:candidates, due) { run.forget_due(on: TODAY, scheduled: true) }

      assert_equal 0, report.count
      assert_not second.reload.forgotten?
      assert_not @leaver.reload.forgotten?
    end

    should "forget nobody on a schedule only a retired JSON key says is on" do
      Tenant.where(id: @tenant.id).update_all(%(org_graph_config = '{"scheduled_forgetting": true}'))

      assert_equal 0, forgetting.forget_due(on: TODAY, scheduled: true).count
      assert_not @leaver.reload.forgotten?
    end

    should "leave nothing elsewhere that names or reaches them" do
      member = create(:tenant_user, tenant: @tenant, person: @leaver)
      theirs = notify(author_name: "Someone Else").notifications.create!(recipient: member.user)
      elsewhere = Noticed::Event.create!(type: "FeedbackReceivedNotifier", params: { tenant_id: SecureRandom.uuid_v7 })
        .notifications.create!(recipient: member.user)
      report = create(:person, tenant: @tenant, hris_raw_data: {
        "work" => { "title" => "Engineer", "reportsTo" => { "id" => "hb-1", "displayName" => "Pat Example hb-1" } }
      })
      ledger = FeedbackExchangeImport.create!(tenant: @tenant, origin: "chip", external_id: "f-1", status: "skipped",
                                              skip_reason: "recipient_inactive", synced_at: Time.current,
                                              record: { "recipient" => { "email" => @leaver.email.upcase } })

      forgetting.forget_due(on: TODAY)

      assert_not Noticed::Notification.exists?(theirs.id)
      assert Noticed::Notification.exists?(elsewhere.id)
      assert_equal({ "title" => "Engineer" }, report.reload.hris_raw_data["work"])
      assert_nil ledger.reload.record
    end

    should "empty this tenant's inbox of a login the grants stream alone links to them" do
      membership = create(:tenant_user, tenant: @tenant, person: nil, user: create(:user, email: "moved@example.com"))
      AccountGrants::Repository.new.with_grants do |grants|
        grants.link_account(tenant_user_id: membership.id, person_id: @leaver.id, effective_on: @tenant.today, match: "admin")
      end
      membership.update_columns(person_id: nil)
      theirs = notify(author_name: "Someone Else").notifications.create!(recipient: membership.user)

      forgetting.forget_due(on: TODAY)

      assert_not Noticed::Notification.exists?(theirs.id)
    end

    should "empty this tenant's inbox of each login with no person that carries their address" do
      stray = create(:tenant_user, tenant: @tenant, person: nil, user: create(:user, email: @leaver.email)).user
      bystander = create(:tenant_user, tenant: @tenant, person: nil).user
      theirs = notify(author_name: "Someone Else").notifications.create!(recipient: stray)
      kept = notify(author_name: "Someone Else").notifications.create!(recipient: bystander)
      elsewhere = Noticed::Event.create!(type: "FeedbackReceivedNotifier", params: { tenant_id: SecureRandom.uuid_v7 })
        .notifications.create!(recipient: stray)

      forgetting.forget_due(on: TODAY)

      assert_not Noticed::Notification.exists?(theirs.id)
      assert Noticed::Notification.exists?(kept.id)
      assert Noticed::Notification.exists?(elsewhere.id)
    end

    should "clear their name where a notification holds their id, and spare a namesake's" do
      namesake = create(:person, tenant: @tenant)
      theirs = notify(author_id: @leaver.id, author_name: @leaver.name,
                      assessee_id: namesake.id, assessee_name: @leaver.name)
      stranger = SecureRandom.uuid_v7
      listed = notify(skipped_ids: [ namesake.id, @leaver.id, stranger ],
                      skipped_names: [ @leaver.name, @leaver.name, "Someone Else" ])

      forgetting.forget_due(on: TODAY)

      assert_nil theirs.reload.params[:author_name]
      assert_equal "Pat Example hb-1", theirs.params[:assessee_name]
      assert_equal [ "Pat Example hb-1", "Someone Else" ], listed.reload.params[:skipped_names]
      assert_equal [ namesake.id, stranger ], listed.params[:skipped_ids]
    end

    should "match on the name, within the tenant only, where an older notification holds no id" do
      kept = notify(author_name: "Someone Else")
      named = notify(author_name: @leaver.name, assessee_name: @leaver.name)
      listed = notify(skipped_names: [ @leaver.name, "Someone Else" ])
      other_tenant = Noticed::Event.create!(type: "FeedbackReceivedNotifier",
        params: { tenant_id: create(:tenant).id, author_name: @leaver.name })

      forgetting.forget_due(on: TODAY)

      assert_equal "Someone Else", kept.reload.params[:author_name]
      assert_nil named.reload.params[:author_name]
      assert_nil named.params[:assessee_name]
      assert_equal [ "Someone Else" ], listed.reload.params[:skipped_names]
      assert_equal "Pat Example hb-1", other_tenant.reload.params[:author_name]
    end

    should "rename them in the context line of a comment on their feedback" do
      namesake = create(:person, tenant: @tenant)
      name = @leaver.name
      theirs = notify(feedback_author_id: @leaver.id, feedback_author_name: name, context: "#{name}'s feedback · Delivery · L2")
      namesakes = notify(feedback_author_id: namesake.id, feedback_author_name: name, context: "#{name}'s feedback · Delivery · L2")
      legacy = notify(context: "#{@leaver.name}'s feedback · Delivery · L2")
      unrelated = notify(context: "Delivery · L2")

      forgetting.forget_due(on: TODAY)

      assert_equal "Former member's feedback · Delivery · L2", theirs.reload.params[:context]
      assert_equal "Pat Example hb-1's feedback · Delivery · L2", namesakes.reload.params[:context]
      assert_equal "Former member's feedback · Delivery · L2", legacy.reload.params[:context]
      assert_equal "Delivery · L2", unrelated.reload.params[:context]
      assert_nil theirs.params[:feedback_author_name]
    end

    should "cut the whole name from the context line when the name holds the delimiter itself" do
      @leaver.update!(name: "Pat's feedback Example")
      name = @leaver.name
      theirs = notify(feedback_author_id: @leaver.id, feedback_author_name: name, context: "#{name}'s feedback · Delivery · L2")
      legacy = notify(context: "#{name}'s feedback · Delivery · L2")

      forgetting.forget_due(on: TODAY)

      assert_equal "Former member's feedback · Delivery · L2", theirs.reload.params[:context]
      assert_equal "Former member's feedback · Delivery · L2", legacy.reload.params[:context]
    end
  end

  context "notifications written from now on" do
    should "drop the names of people already forgotten, as one built before the erasure lands after it" do
      namesake = create(:person, tenant: @tenant)
      name = @leaver.name
      forgetting.forget_due(on: TODAY)

      late = notify(author_id: @leaver.id, author_name: name, assessee_id: namesake.id, assessee_name: name,
                    skipped_ids: [ @leaver.id, namesake.id ], skipped_names: [ name, name ],
                    feedback_author_id: @leaver.id, feedback_author_name: name, context: "#{name}'s feedback · Delivery · L2")

      params = late.reload.params
      assert_nil params[:author_name]
      assert_equal name, params[:assessee_name]
      assert_equal [ namesake.id ], params[:skipped_ids]
      assert_equal [ name ], params[:skipped_names]
      assert_equal "Former member's feedback · Delivery · L2", params[:context]
      assert_nil params[:feedback_author_name]
    end

    should "cut a delimiter-holding name whole from a late context line" do
      name = "Pat's feedback Example"
      @leaver.update!(name: name)
      forgetting.forget_due(on: TODAY)

      late = notify(feedback_author_id: @leaver.id, feedback_author_name: name, context: "#{name}'s feedback · Delivery · L2")

      assert_equal "Former member's feedback · Delivery · L2", late.reload.params[:context]
    end

    should "not reach a login resolved before the erasure and delivered after it" do
      login = create(:tenant_user, tenant: @tenant, person: @leaver).user
      colleague = create(:tenant_user, tenant: @tenant).user
      forgetting.forget_due(on: TODAY)

      FeedbackReceivedNotifier.with(tenant_id: @tenant.id).deliver([ login, colleague ])

      assert_equal [ colleague.id ], Noticed::Notification.where(recipient: [ login, colleague ]).pluck(:recipient_id)
    end

    should "carry the person's id beside every name they copy" do
      pairs = OrgGraph::Forgetting::NAME_PARAMS.merge(OrgGraph::Forgetting::NAME_LIST_PARAMS)
      writers = Rails.root.glob("app/{contexts,jobs}/**/*.rb").select { |path| path.read.include?("Notifier") }

      missing = writers.flat_map do |path|
        source = path.read
        pairs.filter_map do |name_key, id_key|
          "#{path.relative_path_from(Rails.root)}: #{name_key} without #{id_key}" if
            source.include?("#{name_key}:") && !source.include?("#{id_key}:")
        end
      end

      assert_empty missing
    end
  end

  context "#dry_run" do
    should "count who would go, after the HRIS check, and erase nothing" do
      leaver("hb-2", left_on: "2026-09-01")

      report = forgetting(active: [ "hb-2" ]).dry_run(on: TODAY)

      assert_equal OrgGraph::Forgetting::Report.new(count: 1, person_ids: [ @leaver.id ], retention_years: 7), report
      assert_not @leaver.reload.forgotten?
    end

    should "report the period that chose them, though it changes while the HRIS is asked" do
      tenant = @tenant
      hris = Object.new
      hris.define_singleton_method(:active_external_ids) do
        TenantSettings::CommandHandler.new(Tenant.find(tenant.id)).set_retention_period(30)
        []
      end

      report = OrgGraph::Forgetting.new(@tenant, hris:).dry_run(on: TODAY)

      assert_equal [ 7, [ @leaver.id ] ], [ report.retention_years, report.person_ids ]
    end
  end

  context "#forget" do
    setup do
      @recent = leaver("hb-2", left_on: "2033-01-01")
    end

    should "refuse anyone but a tenant admin" do
      member = create(:tenant_user, tenant: @tenant, role: :member)
      context = AuthorizationContext.new(user: member.user, tenant_user: member, person: nil)

      assert_raises(Pundit::NotAuthorizedError) { forgetting.forget(@leaver.id, requested_by: context, on: TODAY) }
    end

    should "refuse a leaver not yet due unless the admin says so, and record who asked" do
      assert_raises(OrgGraph::Forgetting::Refused) { forgetting.forget(@recent.id, requested_by: @admin, on: TODAY) }

      assert forgetting.forget(@recent.id, requested_by: @admin, before_due: true, on: TODAY)
      assert_equal({ reason: "request", requested_by_id: @admin.tenant_user.id },
        last_event(@recent).data.slice(:reason, :requested_by_id))
    end

    should "record a due leaver as retention, still naming who asked" do
      assert forgetting.forget(@leaver.id, requested_by: @admin, on: TODAY)
      assert_equal({ reason: "retention", requested_by_id: @admin.tenant_user.id },
        last_event(@leaver).data.slice(:reason, :requested_by_id))
    end

    should "refuse a global admin with no membership here, as the event could name nobody" do
      context = AuthorizationContext.new(user: create(:user, global_admin: true), tenant_user: nil, person: nil)

      assert_raises(OrgGraph::Forgetting::Refused) { forgetting.forget(@leaver.id, requested_by: context, on: TODAY) }
      assert_not @leaver.reload.forgotten?
    end

    should "answer false, not refuse, for someone already forgotten" do
      assert forgetting.forget(@leaver.id, requested_by: @admin, on: TODAY)

      assert_equal false, forgetting.forget(@leaver.id, requested_by: @admin, on: TODAY)
    end

    should "refuse someone the HRIS still employs" do
      assert_raises(OrgGraph::Forgetting::Refused) do
        forgetting(active: [ "hb-2" ]).forget(@recent.id, requested_by: @admin, before_due: true, on: TODAY)
      end
    end

    should "refuse someone who hasn't left" do
      employed = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "hb-3")
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        .sync_person(employed.id, **PROVENANCE, employment_status: "employed")

      assert_raises(RuntimeError, match: /left/) do
        forgetting.forget(employed.id, requested_by: @admin, before_due: true, on: TODAY)
      end
      assert_not employed.reload.forgotten?
    end
  end

  context "on the tenant's day" do
    should "not forget, nor list, a leaver who falls due tomorrow where the tenant works" do
      @tenant.update!(time_zone: "America/Los_Angeles")
      tomorrow = leaver("hb-2", left_on: "2026-12-10")

      travel_to Time.utc(2033, 12, 10, 4) do
        assert_not_includes forgetting.dry_run.person_ids, tomorrow.id
        assert_not_includes forgetting.forget_due.person_ids, tomorrow.id
      end

      assert_not tomorrow.reload.forgotten?
    end

    should "forget a leaver who falls due today where the tenant works, though the server's day is behind" do
      @tenant.update!(time_zone: "Pacific/Auckland")
      today = leaver("hb-2", left_on: "2026-12-10")

      travel_to Time.utc(2033, 12, 9, 11, 30) do
        assert_includes forgetting.dry_run.person_ids, today.id
        assert_includes forgetting.forget_due.person_ids, today.id
      end

      assert today.reload.forgotten?
    end
  end
end
