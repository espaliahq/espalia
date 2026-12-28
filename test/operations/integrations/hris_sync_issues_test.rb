# frozen_string_literal: true

require "test_helper"

class Operations::Integrations::HrisSyncIssuesTest < ActiveSupport::TestCase
  include OrgGraphFixture
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @admin = create(:tenant_user, tenant: @tenant, role: :admin)
      @member = create(:tenant_user, tenant: @tenant, role: :member)
      @org = build_org_graph(@tenant)
      HrisSyncIssue.create!(provider: "hibob", kind: "in_structure", unit_id: @org[:payments], parent_id: @org[:checkout],
                            structure_unit_id: @org[:engineering], first_seen_on: Date.new(2026, 11, 2), last_seen_on: Date.new(2026, 11, 9))
    end
  end

  def call(tenant_user: @admin)
    ActsAsTenant.with_tenant(@tenant) do
      Operations::Integrations::HrisSyncIssues.call(
        context: AuthorizationContext.new(user: tenant_user.user, tenant_user: tenant_user, person: nil), params: {}
      )
    end
  end

  should "name each issue's units by id and name, with the days a sync read it" do
    assert_equal [ { kind: "in_structure", provider: "hibob",
                     unit_id: @org[:payments], unit_name: "Payments",
                     parent_id: @org[:checkout], parent_name: "Checkout",
                     structure_unit_id: @org[:engineering], structure_unit_name: "Engineering",
                     first_seen_on: "2026-11-02", last_seen_on: "2026-11-09" } ], call[:issues]
  end

  should "hold no leavings_held while the HRIS sync is not configured, as no sync will let them through" do
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40, today: Date.new(2026, 12, 1))
    end

    assert_nil call[:leavings_held]
  end

  should "name each refused field by its setting, id and label, never a value" do
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.create!(provider: "hibob", kind: "refused_field", setting: "fact:country", field_id: "payroll.salary.base",
                            field_label: "Salary", first_seen_on: Date.new(2026, 12, 1), last_seen_on: Date.new(2026, 12, 8))
    end

    assert_equal [ { setting: "Site's country", field_id: "payroll.salary.base", field_label: "Salary",
                     first_seen_on: "2026-12-01", last_seen_on: "2026-12-08" } ], call[:refused_fields]
    assert_equal 1, call[:issues].size
  end

  should "say nothing of a refusal while the HRIS is not configured" do
    assert_nil call[:sync_refused]
  end

  context "for a tenant whose HRIS is configured" do
    setup do
      @tenant.update!(hris_config: build(:tenant, :with_hibob_config).hris_config, hris_credentials: { "service_user_id" => "u", "api_token" => "t" },
                      org_graph_people_projected_at: Time.current)
      @tenant.hris_config.last_synced_at = 1.week.ago
      @tenant.save!
    end

    should "count and name the people whose leaving the last sync let through and couldn't write, leaving out the forgotten" do
      alex, quinn = create(:person, tenant: @tenant, name: "Alex Example"), create(:person, tenant: @tenant, name: "Quinn Example")
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40, people_digest: "f" * 64)
        HrisSyncIssue.record_leavings_unwritten(provider: "hibob", person_ids: [ alex.id, quinn.id ], as_seen: HrisSyncIssue.leavings_held_seen,
                                                today: Date.new(2026, 12, 2))
      end
      quinn.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)

      assert_equal({ count: 1, people: [ { person_id: alex.id, person_name: "Alex Example",
                                          first_seen_on: "2026-12-02", last_seen_on: "2026-12-02" } ] },
                   call[:leavings_held][:unwritten_leavings])
    end

    should "say what the absence brake held, by counts alone, with what to do, and never the people digest" do
      issue = ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                           people_digest: "f" * 64, today: Date.new(2026, 12, 1))
      end

      assert_equal({ hold_id: issue.id, would_leave: 7, missing: 4, inactive: 3, employed: 40, provider: "hibob",
                     first_seen_on: "2026-12-01", last_seen_on: "2026-12-01", message: issue.leavings_held_message,
                     confirmable: true, held_version: issue.held_version, unwritten_leavings: { count: 0, people: [] },
                     confirmation: nil },
                   call[:leavings_held])
      assert_not_includes call.to_json, "f" * 64
      assert_equal [ "in_structure" ], call[:issues].map { it[:kind] }
    end

    should "say a hold can't be let through until the refused sync is back on, beside why it is off" do
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                           people_digest: "f" * 64, today: Date.new(2026, 12, 1))
      end

      result = call

      assert result[:sync_refused]
      assert_match(/The HRIS sync is off, so nobody can let these leavings through yet\./, result[:leavings_held][:message])
      assert_no_match(/an admin can let these leavings through once from the HRIS page/, result[:leavings_held][:message])
    end

    should "hold no leavings_held while the brake holds nothing" do
      assert_nil call[:leavings_held]
    end

    should "mark a hold from a response that held nobody as one no admin can confirm" do
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 7, inactive: 0, employed: 7, returned_nobody: true)
      end

      assert_equal false, call[:leavings_held][:confirmable]
      assert_nil call[:leavings_held][:held_version]
    end

    should "mark a hold recorded with no people digest as one no admin can confirm" do
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40)
      end

      assert_equal false, call[:leavings_held][:confirmable]
      assert_nil call[:leavings_held][:held_version]
    end

    context "with a confirmation" do
      setup do
        ActsAsTenant.with_tenant(@tenant) do
          @hold = HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                                     people_digest: "f" * 64)
          @admin.update!(person: create(:person, tenant: @tenant, name: "Ada Admin"))
          @confirmation = create(:hris_leavings_confirmation, hold_id: @hold.id, counts: @hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                                              people_digest: @hold.held_people_digest,
                                                              confirmed_by_user_id: @admin.user_id,
                                                              confirmed_at: Time.zone.parse("2026-12-02 09:00"))
        end
      end

      should "show no confirmation once the hold reads different people" do
        ActsAsTenant.with_tenant(@tenant) do
          HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40, people_digest: "e" * 64)
        end

        assert_nil call[:leavings_held][:confirmation]
      end

      should "show no confirmation given under another HRIS account" do
        @confirmation.update_columns(connection_digest: "e" * 64)

        assert_nil call[:leavings_held][:confirmation]
      end

      should "say who confirmed the hold, and when, while it waits for a sync" do
        assert_equal({ confirmed_at: "2026-12-02T09:00:00Z", confirmed_by: { id: @admin.user_id, name: "Ada Admin" } },
                     call[:leavings_held][:confirmation])
        assert_nil call[:last_leavings_confirmation]
      end

      should "not ask for a confirmation in the message while one waits for a sync" do
        @tenant.update!(person_development_fed_at: Time.current)

        result = call

        assert_nil result[:sync_refused]
        assert result[:leavings_held][:confirmation]
        assert_match(/Last held on \d+ \w+ \d{4}\.\z/, result[:leavings_held][:message])
        assert_no_match(/an admin can let/, result[:leavings_held][:message])
      end

      should "name a confirmer who has since been forgotten as a former member, keeping their id" do
        ActsAsTenant.with_tenant(@tenant) { @admin.person.update_columns(forgotten_at: Time.current, name: Person::FORMER_MEMBER, email: nil) }

        assert_equal({ id: @admin.user_id, name: Person::FORMER_MEMBER }, call[:leavings_held][:confirmation][:confirmed_by])
      end

      should "give the run and its counts once a sync applied it" do
        ActsAsTenant.with_tenant(@tenant) do
          travel_to(Time.zone.parse("2026-12-03 02:00")) { @confirmation.apply!(correlation_id: "run-1", counts: @confirmation.counts) }
        end

        assert_nil call[:leavings_held]
        assert_equal({ outcome: "applied", confirmed_at: "2026-12-02T09:00:00Z",
                       confirmed_by: { id: @admin.user_id, name: "Ada Admin" }, settled_at: "2026-12-03T02:00:00Z",
                       run: "run-1", counts: { would_leave: 7, missing: 4, inactive: 3, employed: 40 } },
                     call[:last_leavings_confirmation])
      end

      should "give the runs that began, and say some leavings may have been written, once one was attempted" do
        ActsAsTenant.with_tenant(@tenant) do
          travel_to(Time.zone.parse("2026-12-03 02:00")) { @confirmation.record_attempt!(correlation_id: "run-1") }
          travel_to(Time.zone.parse("2026-12-04 02:00")) { HrisSyncIssue.clear_leavings_held }
        end

        assert_equal({ outcome: "attempted", confirmed_at: "2026-12-02T09:00:00Z",
                       confirmed_by: { id: @admin.user_id, name: "Ada Admin" }, settled_at: "2026-12-04T02:00:00Z",
                       runs: [ { run: "run-1", began_at: "2026-12-03T02:00:00Z" } ],
                       message: Operations::Integrations::HrisSyncIssues::ATTEMPTED },
                     call[:last_leavings_confirmation])
      end

      should "give the counts a run wrote when the confirmation was withdrawn while it ran" do
        ActsAsTenant.with_tenant(@tenant) do
          travel_to(Time.zone.parse("2026-12-03 02:00")) do
            @confirmation.record_attempt!(correlation_id: "run-1")
            HrisSyncIssue.clear_leavings_held
            @confirmation.record_written!(correlation_id: "run-1", counts: { "would_leave" => 2, "missing" => 2, "inactive" => 0, "employed" => 40 })
          end
        end

        assert_equal [ { run: "run-1", began_at: "2026-12-03T02:00:00Z", written: { would_leave: 2, missing: 2, inactive: 0, employed: 40 } } ],
                     call[:last_leavings_confirmation][:runs]
      end

      should "give the run and the counts it wrote, and say it could not write the rest, once it fell short" do
        ActsAsTenant.with_tenant(@tenant) do
          travel_to(Time.zone.parse("2026-12-03 02:00")) do
            @confirmation.record_attempt!(correlation_id: "run-1")
            @confirmation.fall_short!(correlation_id: "run-1", counts: { "would_leave" => 5, "missing" => 5, "inactive" => 0, "employed" => 12 })
          end
        end

        assert_equal({ outcome: "attempted", confirmed_at: "2026-12-02T09:00:00Z",
                       confirmed_by: { id: @admin.user_id, name: "Ada Admin" }, settled_at: "2026-12-03T02:00:00Z",
                       run: "run-1", counts: { would_leave: 5, missing: 5, inactive: 0, employed: 12 },
                       message: Operations::Integrations::HrisSyncIssues::FELL_SHORT },
                     call[:last_leavings_confirmation])
      end

      should "show no other tenant's confirmation, pending or settled" do
        other = create(:tenant)
        ActsAsTenant.with_tenant(other) do
          create(:hris_leavings_confirmation)
          create(:hris_leavings_confirmation, outcome: "voided", settled_at: 1.minute.from_now)
        end
        ActsAsTenant.with_tenant(@tenant) { @confirmation.destroy! }

        assert_nil call[:leavings_held][:confirmation]
        assert_nil call[:last_leavings_confirmation]
      end

      should "say nothing was let through once one was voided" do
        ActsAsTenant.with_tenant(@tenant) do
          travel_to(Time.zone.parse("2026-12-04 02:00")) { HrisSyncIssue.clear_leavings_held }
        end

        assert_equal({ outcome: "voided", confirmed_at: "2026-12-02T09:00:00Z",
                       confirmed_by: { id: @admin.user_id, name: "Ada Admin" }, settled_at: "2026-12-04T02:00:00Z",
                       void_reason: "hold_changed", message: Operations::Integrations::HrisSyncIssues::VOIDED["hold_changed"] },
                     call[:last_leavings_confirmation])
      end

      should "name the sync's ordinary rule, not the confirmation, as deciding the leavings a below-brake sync found" do
        counts = { "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 70 }
        ActsAsTenant.with_tenant(@tenant) do
          travel_to(Time.zone.parse("2026-12-04 02:00")) { HrisLeavingsConfirmation.void_pending!(counts:, reason: "below_brake") }
        end

        assert_equal({ outcome: "voided", confirmed_at: "2026-12-02T09:00:00Z",
                       confirmed_by: { id: @admin.user_id, name: "Ada Admin" }, settled_at: "2026-12-04T02:00:00Z",
                       void_reason: "below_brake", counts: counts.symbolize_keys,
                       message: "The next sync found 6 people leaving, too few for the brake to hold, so the sync's " \
                                "ordinary rule decides their leaving, not this confirmation, which let nobody through. " \
                                "If the hold still shows, leavings_held says whether it still stands." },
                     call[:last_leavings_confirmation])
      end

      should "say no one left, never that anyone was marked as left, when a below-brake sync found no one leaving" do
        counts = { "would_leave" => 0, "missing" => 0, "inactive" => 0, "employed" => 12 }
        ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.void_pending!(counts:, reason: "below_brake") }

        message = call[:last_leavings_confirmation][:message]
        assert_equal "The next sync found no one leaving, so this confirmation let nobody through.", message
        assert_no_match(/marked|left|cleared/, message)
      end

      should "name one person in the singular" do
        counts = { "would_leave" => 1, "missing" => 0, "inactive" => 1, "employed" => 12 }
        ActsAsTenant.with_tenant(@tenant) { HrisLeavingsConfirmation.void_pending!(counts:, reason: "below_brake") }

        assert_match "found 1 person leaving", call[:last_leavings_confirmation][:message]
      end

      should "read a void reason from a later release as an unrecorded one" do
        ActsAsTenant.with_tenant(@tenant) do
          @confirmation.update_columns(outcome: "voided", settled_at: Time.zone.parse("2026-12-04 02:00"))
        end
        later = HrisLeavingsConfirmation.instance_method(:void_reason)
        HrisLeavingsConfirmation.define_method(:void_reason) { "from_a_later_release" }
        begin
          assert_equal Operations::Integrations::HrisSyncIssues::VOIDED[nil], call[:last_leavings_confirmation][:message]
        ensure
          HrisLeavingsConfirmation.define_method(:void_reason, later)
        end
      end

      should "say the hold may still be waiting once an operator voided its confirmation" do
        ActsAsTenant.with_tenant(@tenant) do
          @confirmation.update_columns(outcome: "voided", void_reason: "operator", settled_at: Time.zone.parse("2026-12-04 02:00"))
        end

        result = call
        assert_equal "operator", result[:last_leavings_confirmation][:void_reason]
        assert_equal Operations::Integrations::HrisSyncIssues::VOIDED["operator"], result[:last_leavings_confirmation][:message]
        assert result[:leavings_held]
      end

      should "leave whether the hold can be confirmed again, or has been, to leavings_held after an operator void" do
        ActsAsTenant.with_tenant(@tenant) do
          @confirmation.update_columns(outcome: "voided", void_reason: "operator", settled_at: Time.zone.parse("2026-12-04 02:00"))
          create(:hris_leavings_confirmation, hold_id: @hold.id, counts: @hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                              people_digest: @hold.held_people_digest, confirmed_by_user_id: @admin.user_id)
        end

        result = call
        assert result[:leavings_held][:confirmation]
        assert_equal "operator", result[:last_leavings_confirmation][:void_reason]
        refute_match(/waiting/, result[:last_leavings_confirmation][:message])
      end

      should "say only that nothing was let through when the void reason wasn't recorded" do
        ActsAsTenant.with_tenant(@tenant) do
          @confirmation.update_columns(outcome: "voided", settled_at: Time.zone.parse("2026-12-04 02:00"))
        end

        assert_equal({ void_reason: nil, message: Operations::Integrations::HrisSyncIssues::VOIDED[nil] },
                     call[:last_leavings_confirmation].slice(:void_reason, :message))
      end
    end

    should "carry the HRIS page's notice and its runbooks while the Org Graph does not feed Person Development" do
      refusal = Hris::SyncRefused.for(@tenant)

      assert_equal({ message: refusal.message, runbooks: [ Hris::SyncRefused::PERSON_DEVELOPMENT_RUNBOOK ] }, call[:sync_refused])
      assert_includes refusal.message, Hris::SyncRefused::PERSON_DEVELOPMENT_RUNBOOK
    end

    should "say nothing of a refusal once the tenant is fed" do
      @tenant.update!(person_development_fed_at: Time.current)

      assert_nil call[:sync_refused]
    end

    should "name only the people runbook for a fed tenant whose people the Org Graph does not hold" do
      @tenant.update!(person_development_fed_at: Time.current, org_graph_people_projected_at: nil)

      assert_equal [ Hris::SyncRefused::PEOPLE_RUNBOOK ], call[:sync_refused][:runbooks]
      assert_includes call[:sync_refused][:message], Hris::SyncRefused::PEOPLE_RUNBOOK
    end
  end

  should "name each person whose sign-in waits to be settled, by id and name only" do
    login = create(:user, email: "first@example.com")
    create(:user, email: "renamed@example.com")
    person = ActsAsTenant.with_tenant(@tenant) do
      create(:person, tenant: @tenant, name: "Pat Example", email: "first@example.com").tap do |person|
        create(:tenant_user, tenant: @tenant, user: login, person:)
        travel_to(Date.new(2026, 11, 2)) { person.update!(email: "renamed@example.com") }
      end
    end

    assert_equal [ { person_id: person.id, person_name: "Pat Example", first_seen_on: "2026-11-02", last_seen_on: "2026-11-02" } ],
                 call[:sign_ins]
  end

  context "with leaving dates held" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @pat = create(:person, tenant: @tenant, name: "Pat Example", email: "pat@example.com")
        forgotten = create(:person, tenant: @tenant)
        [ @pat, forgotten ].each do |person|
          HrisSyncIssue.record_leaving_date_held(person_id: person.id, provider: "hibob", hris_left_on: Date.new(2026, 8, 15),
                                                 held_left_on: Date.new(2026, 11, 1), today: Date.new(2026, 11, 1))
        end
        forgotten.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
      end
    end

    should "name each person by id and name, with both dates and the days a sync saw it, leaving out the forgotten" do
      assert_equal [ { person_id: @pat.id, person_name: "Pat Example", hris_left_on: "2026-08-15", held_left_on: "2026-11-01",
                       first_seen_on: "2026-11-01", last_seen_on: "2026-11-01" } ], call[:held_leavings]
    end

    should "give a member who is not an admin nothing" do
      assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: @member) }
    end
  end

  context "with returns held" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @pat = create(:person, tenant: @tenant, name: "Pat Example", email: "pat@example.com")
        forgotten = create(:person, tenant: @tenant)
        [ @pat, forgotten ].each do |person|
          HrisSyncIssue.record_return_held(person_id: person.id, provider: "hibob", hris_returned_on: Date.new(2026, 11, 5),
                                           held_left_on: Date.new(2026, 11, 20), today: Date.new(2026, 11, 5))
        end
        forgotten.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current)
      end
    end

    should "name each person by id and name, with both dates and the days a sync saw it, leaving out the forgotten" do
      assert_equal [ { person_id: @pat.id, person_name: "Pat Example", hris_returned_on: "2026-11-05", held_left_on: "2026-11-20",
                       first_seen_on: "2026-11-05", last_seen_on: "2026-11-05" } ], call[:held_returns]
    end
  end

  should "refuse a member who is not an admin" do
    assert_raises(Pundit::NotAuthorizedError) { call(tenant_user: @member) }
  end

  should "show nothing of another tenant's issues" do
    ActsAsTenant.with_tenant(@tenant) do
      HrisSyncIssue.record_leaving_date_held(person_id: create(:person, tenant: @tenant).id, provider: "hibob",
                                             hris_left_on: Date.new(2026, 8, 15), held_left_on: Date.new(2026, 11, 1), today: Date.new(2026, 11, 1))
    end
    assert_equal 1, call[:held_leavings].size

    other = create(:tenant)
    admin = ActsAsTenant.with_tenant(other) { create(:tenant_user, tenant: other, role: :admin) }

    result = ActsAsTenant.with_tenant(other) do
      Operations::Integrations::HrisSyncIssues.call(
        context: AuthorizationContext.new(user: admin.user, tenant_user: admin, person: nil), params: {}
      )
    end

    assert_empty result[:issues]
    assert_empty result[:sign_ins]
    assert_empty result[:held_leavings]
    assert_empty result[:held_returns]
  end
end
