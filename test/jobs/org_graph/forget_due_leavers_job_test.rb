# frozen_string_literal: true

require "test_helper"

class OrgGraph::ForgetDueLeaversJobTest < ActiveJob::TestCase
  PROVENANCE = { provider: "espalia", effective_on: "2020-01-01" }.freeze

  def tenant_with_leaver(scheduled:, left_on: "2010-01-01")
    tenant = create(:tenant)
    TenantSettings::CommandHandler.new(tenant).enable_scheduled_forgetting { 1 } if scheduled
    leaver = ActsAsTenant.with_tenant(tenant) do
      person = create(:person, tenant:)
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.sync_person(person.id, **PROVENANCE, employment_status: "employed")
      handler.sync_person(person.id, **PROVENANCE, effective_on: [ left_on, PROVENANCE[:effective_on] ].max, employment_status: "left", left_on:)
      person
    end
    [ tenant, leaver ]
  end

  should "forget due leavers only where the schedule is on, as the system" do
    on, = tenant_with_leaver(scheduled: true)
    _, spared = tenant_with_leaver(scheduled: false)
    forgotten = ActsAsTenant.with_tenant(on) { Person.first }

    OrgGraph::ForgetDueLeaversJob.perform_now

    assert forgotten.reload.forgotten?
    assert_not spared.reload.forgotten?
    stream = ActsAsTenant.with_tenant(on) { EventStreamNaming.person_stream(forgotten.id) }
    event = Rails.configuration.event_store.read.stream(stream).last
    assert_equal "system", event.metadata[:acting_via]
  end

  should "keep going past a tenant whose run fails" do
    failing, kept = tenant_with_leaver(scheduled: true)
    _, forgotten = tenant_with_leaver(scheduled: true)
    real = OrgGraph::Forgetting.method(:new)
    fake = ->(tenant, **) { tenant == failing ? raise("unreachable") : real.call(tenant) }

    OrgGraph::Forgetting.stub(:new, fake) { OrgGraph::ForgetDueLeaversJob.perform_now }

    assert_not kept.reload.forgotten?
    assert forgotten.reload.forgotten?
  end

  should "report a leaver held back as the only admin, by count alone" do
    tenant, leaver = tenant_with_leaver(scheduled: true)
    ActsAsTenant.with_tenant(tenant) { create(:tenant_user, tenant:, person: leaver, role: :admin) }
    reported = []
    report = ->(error, **options) { reported << [ error, options ] }

    Rails.error.stub(:report, report) { OrgGraph::ForgetDueLeaversJob.perform_now }

    assert_not leaver.reload.forgotten?
    error, options = reported.sole
    assert_instance_of OrgGraph::Forgetting::LastAdmin, error
    assert_equal :warning, options[:severity]
    assert_equal({ tenant_id: tenant.id, held_back: 1, job: OrgGraph::ForgetDueLeaversJob.name }, options[:context])
  end

  should "record a tenant whose only admin has left, while a member remains, as having no admitted admin" do
    tenant, leaver = tenant_with_leaver(scheduled: true)
    ActsAsTenant.with_tenant(tenant) do
      create(:tenant_user, tenant:, role: :admin, person: create(:person, tenant:, status: "inactive"))
      create(:tenant_user, tenant:, person: create(:person, tenant:))
      leaver.update!(status: "inactive")
    end

    OrgGraph::ForgetDueLeaversJob.perform_now

    assert ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.exists?(kind: "no_admin") }
  end

  should "check every organisation's admins, scheduled or not, and keep going past one whose check fails" do
    failing, checked = create_list(:tenant, 2).each do |tenant|
      ActsAsTenant.with_tenant(tenant) do
        [ :admin, :member ].each { create(:tenant_user, tenant:, role: it, person: create(:person, tenant:)) }
      end
    end
    real = HrisSyncIssue.method(:check_no_admin)
    fake = ->(**) { ActsAsTenant.current_tenant == failing ? raise("unreachable") : real.call }
    reported = []

    Rails.error.stub(:report, ->(error, **) { reported << error.message }) do
      HrisSyncIssue.stub(:check_no_admin, fake) { OrgGraph::ForgetDueLeaversJob.perform_now }
    end

    assert ActsAsTenant.with_tenant(checked) { HrisSyncIssue.exists?(kind: "one_admin") }
    assert_equal [ "unreachable" ], reported
  end

  should "tell every organisation's only admin once on the first run, and nobody on the next" do
    admins = create_list(:tenant, 2).map do |tenant|
      ActsAsTenant.with_tenant(tenant) do
        create(:tenant_user, tenant:, role: :member, person: create(:person, tenant:))
        create(:tenant_user, tenant:, role: :admin, person: create(:person, tenant:)).user
      end
    end
    told = -> { admins.map { it.notifications.joins(:event).where(noticed_events: { type: "SoleAdminNotifier" }).count } }

    OrgGraph::ForgetDueLeaversJob.perform_now
    assert_equal [ 1, 1 ], told.call

    OrgGraph::ForgetDueLeaversJob.perform_now
    assert_equal [ 1, 1 ], told.call
  end

  should "forget every due leaver before any organisation's admin check runs" do
    tenant, leaver = tenant_with_leaver(scheduled: true)
    create(:tenant)
    forgotten_at_first_check = nil
    real = HrisSyncIssue.method(:check_no_admin)
    first = lambda do |**kw|
      forgotten_at_first_check = leaver.reload.forgotten? if forgotten_at_first_check.nil?
      real.call(**kw)
    end

    HrisSyncIssue.stub(:check_no_admin, first) { OrgGraph::ForgetDueLeaversJob.perform_now }

    assert forgotten_at_first_check, "an admin check ran before #{tenant.id}'s leaver was forgotten"
  end

  should "still check every organisation's admins when forgetting raises" do
    tenant_with_leaver(scheduled: true)
    other = create(:tenant)
    ActsAsTenant.with_tenant(other) do
      [ :admin, :member ].each { create(:tenant_user, tenant: other, role: it, person: create(:person, tenant: other)) }
    end

    OrgGraph::Forgetting.stub(:key, nil) do
      assert_raises(OrgGraph::Forgetting::KeyMissing) { OrgGraph::ForgetDueLeaversJob.perform_now }
    end
    assert ActsAsTenant.with_tenant(other) { HrisSyncIssue.exists?(kind: "one_admin") }
  end

  should "fail loudly, forgetting nobody, without the key" do
    _, leaver = tenant_with_leaver(scheduled: true)

    OrgGraph::Forgetting.stub(:key, nil) do
      assert_raises(OrgGraph::Forgetting::KeyMissing) { OrgGraph::ForgetDueLeaversJob.perform_now }
    end
    assert_not leaver.reload.forgotten?
  end

  should "forget each tenant's leavers on that tenant's own day" do
    behind, waiting = tenant_with_leaver(scheduled: true, left_on: "2026-12-10")
    ahead, due = tenant_with_leaver(scheduled: true, left_on: "2026-12-10")
    behind.update!(time_zone: "America/Los_Angeles")
    ahead.update!(time_zone: "Pacific/Auckland")

    travel_to(Time.utc(2033, 12, 9, 12)) { OrgGraph::ForgetDueLeaversJob.perform_now }

    assert_not waiting.reload.forgotten?
    assert due.reload.forgotten?
  end
end
