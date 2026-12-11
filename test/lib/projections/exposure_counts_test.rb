# frozen_string_literal: true

require "test_helper"
require "rake"

class Projections::ExposureCountsTest < ActiveSupport::TestCase
  setup do
    @tenant = create(:tenant)
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person)
      OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).record_person(@person.id, **OrgGraph::PeopleCutover.row_facts(@person))
    end
  end

  test "count a tenant's rows and events for a projection, writing nothing" do
    counts = assert_no_difference -> { OrgFactPeriod.unscoped.count } do
      Projections::ExposureCounts.call(names: [ "org_graph/history" ])
    end

    report = counts.fetch("org_graph/history")
    row = report[:tenants].find { it.tenant_id == @tenant.id }
    assert_includes report[:tables], "org_fact_periods"
    assert_equal OrgFactPeriod.unscoped.where(tenant_id: @tenant.id).count, row.rows
    assert_operator row.events, :>=, 1
    assert_not_nil row.last_event_at
  end

  test "report the last event's time exactly, whatever the app's zone" do
    created_at = Time.find_zone("UTC").parse(ActiveRecord::Base.connection.select_value("SELECT max(created_at)::text FROM event_store_events"))

    last_at = Time.use_zone("Australia/Sydney") do
      Projections::ExposureCounts.call(names: [ "org_graph/history" ])
        .fetch("org_graph/history")[:tenants].find { it.tenant_id == @tenant.id }.last_event_at
    end

    assert_in_delta created_at.to_f, last_at.to_f, 0.001
  end

  test "count the tenant's own row in a table it owns without a tenant_id" do
    ActsAsTenant.with_tenant(@tenant) do
      ReferenceCurrency.create!(currency: "EUR")
      save_planning_input!(:pay_bands, PayBand.new(currency: "EUR", period: "year", minimum: 0, midpoint: 60_000, maximum: 70_000)
                                              .tap { it.match_on(role: create(:framework_role)) })
    end

    report = Projections::ExposureCounts.call(names: [ "tenant_planning_inputs/tables" ]).fetch("tenant_planning_inputs/tables")

    assert_includes report[:tables], "tenants"
    assert_equal 1, PayBand.unscoped.where(tenant_id: @tenant.id).count
    assert_equal 3, report[:tenants].find { it.tenant_id == @tenant.id }.rows
  end

  test "refuse to write while it counts" do
    error = assert_raises(ActiveRecord::StatementInvalid) do
      Projections::ExposureCounts.stub(:report, ->(*) { Tenant.create!(name: "x", slug: "x-#{SecureRandom.hex(3)}") }) do
        Projections::ExposureCounts.call(names: [ "org_graph/history" ])
      end
    end
    assert_match(/read-only transaction/, error.message)
  end

  test "print counts, ids and timestamps only" do
    io = StringIO.new
    Projections::ExposureCounts.render(Projections::ExposureCounts.call(names: [ "org_graph/history" ]), io:)

    assert_match(/^org_graph\/history version=\S+ applied_at=\S+ tables=org_fact_periods$/, io.string)
    assert_match(/^  tenant=#{@tenant.id} owned_rows=\d+ events=\d+ last_event_at=\S+$/, io.string)
    assert_no_match(/#{Regexp.escape(@person.name)}/, io.string)
  end

  test "read names split by a semicolon and a space as each name once" do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task["events:projections:exposure"].reenable
    asked = nil

    Projections::ExposureCounts.stub(:call, ->(names:) { (asked = names) && {} }) do
      Rake::Task["events:projections:exposure"].invoke("org_graph/history; org_graph/members")
    end

    assert_equal %w[org_graph/history org_graph/members], asked
  end
end
