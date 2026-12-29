# frozen_string_literal: true

require "test_helper"
require_relative "../../../support/rebuild_lock"

class Hris::Hibob::AdapterTest < ActiveSupport::TestCase
  include RebuildLock
  include ActiveJob::TestHelper

  setup do
    # A tenant that synced before the Org Graph, then cut its people over; Hris::FirstSyncTest covers a first sync.
    @tenant = create(:tenant, :with_hibob_config)
    @tenant.hris_config.last_synced_at = 1.week.ago
    @tenant.save!
    ActsAsTenant.current_tenant = @tenant
    @tenant.claim_hris_facts!
    assert OrgGraph::PeopleCutover.new(@tenant).run(apply: true).applied

    @fixture = JSON.parse(
      File.read(Rails.root.join("test/fixtures/files/hibob/people_search_response.json"))
    )
  end

  teardown do
    ActsAsTenant.current_tenant = nil
  end

  context "newcomers a run saved before the HRIS account changed in Pass 2b (#1053)" do
    setup do
      @change_account = -> { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") }
      @newcomers = -> { Person.where(external_id: %w[bob-001 bob-002 bob-003]).order(:external_id) }
      @unrecorded = -> { @newcomers.().reject { recorded_in_org_graph?(it) } }
    end

    should "queue each to be recorded from their row, and record none from the response" do
      result = changing_account_in_pass_2b(@fixture["employees"], @change_account)

      assert_equal 3, result[:newcomers_recorded_from_rows]
      assert_equal 3, @unrecorded.().size
      assert_enqueued_jobs 3, only: OrgGraph::RecordSignedInPersonJob
    end

    should "be recorded from their rows, a leaver as having left, once the HRIS is disconnected" do
      perform_enqueued_jobs(only: OrgGraph::RecordSignedInPersonJob) do
        changing_account_in_pass_2b(@fixture["employees"], -> { Tenant.find(@tenant.id).disconnect_hris! })
      end

      assert_empty @unrecorded.()
      assert_equal %w[employed employed left], @newcomers.().map { recorded(it)[:employment_status] }
    end

    should "be recorded, the leaver included, when the account saved no longer returns them" do
      perform_enqueued_jobs(only: OrgGraph::RecordSignedInPersonJob) { changing_account_in_pass_2b(@fixture["employees"], @change_account) }
      someone_else = @fixture["employees"].first.deep_dup.merge("id" => "other-001", "email" => "someone.else@example.com")

      build_adapter([ someone_else ]).sync_people

      assert_empty @unrecorded.()
      assert(@newcomers.().all? { it.reload.status == "inactive" })
    end

    should "be recorded once by the next run under the account saved, when it gets there first" do
      changing_account_in_pass_2b(@fixture["employees"], @change_account)
      build_adapter(@fixture["employees"]).sync_people
      recorded_by_the_run = @newcomers.().map { Rails.configuration.event_store.read.stream(stream_of(it)).count }

      perform_enqueued_jobs(only: OrgGraph::RecordSignedInPersonJob)

      assert_empty @unrecorded.()
      assert_equal recorded_by_the_run, @newcomers.().map { Rails.configuration.event_store.read.stream(stream_of(it)).count }
    end

    should "leave a newcomer forgotten before their job runs unrecorded" do
      changing_account_in_pass_2b(@fixture["employees"], @change_account)
      forgotten = @newcomers.().first
      forgotten.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current, status: "inactive")

      perform_enqueued_jobs(only: OrgGraph::RecordSignedInPersonJob)

      assert_not recorded_in_org_graph?(forgotten)
      assert_equal 2, (@newcomers.().to_a - [ forgotten ]).count { recorded_in_org_graph?(it) }
    end

    should "report a newcomer it could not queue, and finish the sync" do
      result = nil
      reports = capture_error_reports(RuntimeError) do
        OrgGraph::RecordSignedInPersonJob.stub(:perform_later, ->(*) { raise "queue unavailable" }) do
          result = changing_account_in_pass_2b(@fixture["employees"], @change_account)
        end
      end

      assert_equal 3, reports.size
      assert(reports.all? { it.context[:job] == "OrgGraph::RecordSignedInPersonJob" })
      assert_not_nil @tenant.reload.hris_config.last_synced_at
      assert_equal 3, result[:newcomers_recorded_from_rows]
    end

    should "record a newcomer who starts later as pending from the start the run read" do
      start = (@tenant.today + 30).iso8601
      employees = @fixture["employees"].deep_dup.each { it["work"]["startDate"] = start if it["id"] == "bob-001" }

      perform_enqueued_jobs(only: OrgGraph::RecordSignedInPersonJob) do
        changing_account_in_pass_2b(employees, -> { Tenant.find(@tenant.id).disconnect_hris! })
      end

      starter = recorded(@newcomers.().first)
      assert_equal [ "pending", start ], [ starter[:employment_status], starter[:started_on].to_s ]
    end

    should "queue each newcomer even when a later pass raises" do
      adapter = build_adapter(@fixture["employees"])
      change = @change_account
      adapter.singleton_class.prepend(Module.new do
        define_method(:record_org_graph_differences) { |*args| change.call.then { super(*args) } }
        define_method(:apply_confirmed_leavings) { |*| raise "a later pass failed" }
      end)

      assert_raises(RuntimeError) { adapter.sync_people }

      assert_enqueued_jobs 3, only: OrgGraph::RecordSignedInPersonJob
    end

    should "save no more rows once the account changes in Pass 1" do
      adapter = build_adapter(@fixture["employees"])
      change = @change_account
      adapter.singleton_class.prepend(Module.new do
        define_method(:save_person) do |*args|
          change.call if (@saves = @saves.to_i + 1) == 2
          super(*args)
        end
      end)

      result = adapter.sync_people

      assert_equal %w[bob-001], Person.where(external_id: %w[bob-001 bob-002 bob-003]).pluck(:external_id)
      assert_equal 2, result[:people_skipped_after_account_change]
      assert_empty result[:errors]
      assert_enqueued_jobs 1, only: OrgGraph::RecordSignedInPersonJob
    end
  end

  context "a run whose HRIS account changes before it finishes (#1053)" do
    setup do
      @tenant.hris_config.first_sync_stopped = "waited"
      @tenant.hris_config.last_synced_at = nil
      @tenant.save!
    end

    should "stamp no sync time, and keep the stop, once another account is saved" do
      changing_account_in_pass_2b(@fixture["employees"], -> { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") })

      assert_nil @tenant.reload.hris_config.last_synced_at
      assert_equal "waited", @tenant.hris_config.first_sync_stopped
    end

    should "stamp no sync time once the HRIS is disconnected" do
      changing_account_in_pass_2b(@fixture["employees"], -> { Tenant.find(@tenant.id).disconnect_hris! })

      assert_nil @tenant.reload.hris_config.last_synced_at
    end

    should "stamp the sync time, and clear the stop, when only the sync is switched off" do
      changing_account_in_pass_2b(@fixture["employees"], -> { Tenant.find(@tenant.id).tap { it.hris_config.sync_enabled = false }.save! })

      assert_not_nil @tenant.reload.hris_config.last_synced_at
      assert_nil @tenant.hris_config.first_sync_stopped
    end
  end

  context "a stored field a level or fact may not read" do
    setup do
      @searches = []
      @fields = [
        { "id" => "column_test_id", "categoryId" => "work", "name" => "Level", "jsonPath" => "work.customColumns.column_test_id", "type" => "text" },
        { "id" => "column_cc", "categoryId" => "work", "name" => "Cost centre", "jsonPath" => "work.customColumns.column_cc", "type" => "text" },
        { "id" => "salary", "categoryId" => "payroll", "name" => "Salary", "jsonPath" => "payroll.salary.base", "type" => "currency" }
      ]
      @handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
    end

    should "be left out of the people search, while the fields that pass are asked for" do
      @handler.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "work.customColumns.column_cc" }, effective_on: Date.current)
      @handler.set_fact_provider("site", "hibob", fields: { country: "payroll.salary.base" }, effective_on: Date.current)

      result = sync_on_stubbed_http(@fields, @searches)

      assert_equal 1, @searches.size
      assert_not_includes searched_fields, "payroll.salary.base"
      assert_includes searched_fields, "work.customColumns.column_cc"
      assert_includes searched_fields, "work.customColumns.column_test_id"
      assert_equal 3, result[:created]
      assert_equal [ [ "fact:country", "payroll.salary.base", "Salary" ] ],
        HrisSyncIssue.where(kind: "refused_field").pluck(:setting, :field_id, :field_label)
    end

    should "leave a refused level field out of the people search" do
      @tenant.update_hris!(settings: { level_field_id: "payroll.salary.base" })

      sync_on_stubbed_http(@fields, @searches)

      assert_not_includes searched_fields, "payroll.salary.base"
      assert_equal [ "Level" ], HrisSyncIssue.refused_rows.map(&:setting_name)
    end

    should "clear the issue once the stored field passes, keeping no value" do
      @tenant.update_hris!(settings: { level_field_id: "payroll.salary.base" })
      sync_on_stubbed_http(@fields, @searches)
      @tenant.update_hris!(settings: { level_field_id: "work.customColumns.column_test_id" })

      sync_on_stubbed_http(@fields, @searches)

      assert_not HrisSyncIssue.exists?(kind: "refused_field")
    end

    should "name a mirrored structure level whose field is refused, and leave it unmirrored" do
      team = SecureRandom.uuid_v7
      @handler.define_taxonomy([ { level_id: team, name: "Team" } ], effective_on: Date.current)
      @handler.set_level_provider(team, "hibob", field: "payroll.salary.base", effective_on: Date.current)

      sync_on_stubbed_http(@fields, @searches)

      assert_not_includes searched_fields, "payroll.salary.base"
      assert_equal [ "Structure level: Team" ], HrisSyncIssue.refused_rows.map(&:setting_name)
      assert_not OrgUnit.exists?(level_id: team)
    end

    should "leave a field the HRIS no longer lists out of the people search" do
      @tenant.update_hris!(settings: { level_field_id: "work.customColumns.column_gone" })

      sync_on_stubbed_http(@fields, @searches)

      assert_not_includes searched_fields, "work.customColumns.column_gone"
      assert_equal [ [ "level_field", "work.customColumns.column_gone", nil ] ],
        HrisSyncIssue.where(kind: "refused_field").pluck(:setting, :field_id, :field_label)
    end

    should "leave every stored field out, and still sync, when the field list can't be read" do
      @handler.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "work.customColumns.column_cc" }, effective_on: Date.current)

      result = sync_on_stubbed_http({ "error" => "down" }, @searches)

      assert_not_includes searched_fields, "work.customColumns.column_cc"
      assert_not_includes searched_fields, "work.customColumns.column_test_id"
      assert_equal 3, result[:created]
      assert(result[:errors].any? { it[:error].include?("no level or fact field was asked for") })
    end

    should "never put the HRIS's answer into the errors when the field list can't be read" do
      @handler.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "work.customColumns.column_cc" }, effective_on: Date.current)
      error = Hris::Hibob::Errors::ApiError.new(status: 503, body: "secret-body")

      result = sync_on_stubbed_http(@fields, @searches, catalogue_error: error)

      assert(result[:errors].any? { it[:error] == "HiBob's field lists could not be read (Hris::Hibob::Errors::ApiError), so no level or fact field was asked for." })
      assert(result[:errors].none? { it[:error].include?("secret-body") })
    end

    should "record its refused fields for its own tenant when the job sets none" do
      other = create(:tenant)
      ActsAsTenant.with_tenant(other) do
        HrisSyncIssue.create!(kind: "refused_field", provider: "hibob", setting: "level_field", field_id: "payroll.salary.base",
                              first_seen_on: Date.current, last_seen_on: Date.current)
      end
      @tenant.update_hris!(settings: { level_field_id: "payroll.salary.base" })
      ActsAsTenant.current_tenant = nil

      sync_on_stubbed_http(@fields, @searches)

      assert_equal [ [ @tenant.id, "level_field" ], [ other.id, "level_field" ] ].sort,
        ActsAsTenant.without_tenant { HrisSyncIssue.where(kind: "refused_field").pluck(:tenant_id, :setting).sort }
    end

    should "write no level or fact from a refused field the base request returns anyway" do
      @fields << { "id" => "type", "categoryId" => "payroll", "name" => "Employment type", "jsonPath" => "payroll.employment.type", "type" => "list" }
      @tenant.update_hris!(settings: { level_field_id: "payroll.employment.type" })
      @handler.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "payroll.employment.type" }, effective_on: Date.current)
      @recorded = org_graph_events.size

      sync_on_stubbed_http(@fields, @searches)

      recorded = new_events.grep(OrgGraph::Events::PersonRecorded)
      assert_not_empty recorded
      assert_equal [ nil ], recorded.map { it.data.values_at(:level, :cost_centre).uniq }.flatten.uniq
    end

    should "map no level or fact from a refused field the base request returns, in the sync, the preview or the handover" do
      @fields << { "id" => "type", "categoryId" => "payroll", "name" => "Employment type", "jsonPath" => "payroll.employment.type", "type" => "list" }
      @fields << { "id" => "department", "categoryId" => "work", "name" => "Department", "jsonPath" => "work.department", "type" => "text" }
      @tenant.update_hris!(settings: { level_field_id: "payroll.employment.type" })
      @handler.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "payroll.employment.type" }, effective_on: Date.current)
      mapped = Hash.new { |all, path| all[path] = [] }
      path = nil
      build = Hris::Hibob::ResponseMapper.method(:new)
      Hris::Hibob::ResponseMapper.stub(:new, ->(raw, **asked) { mapped[path] << asked if asked.any?; build.call(raw, **asked) }) do
        path = :sync
        sync_on_stubbed_http(@fields, @searches)
        written = org_graph_events.size
        path = :preview
        preview = on_stubbed_http(@fields, @searches, handed_in: true) { it.read_field("work.department", kind: :text) }
        path = :handover
        handover = on_stubbed_http(@fields, @searches, handed_in: true) { it.read_field_rows("work.department", kind: :text) }

        assert_equal written, org_graph_events.size, "the preview and the handover write nothing"
        assert_equal %w[Engineering], [ *preview.values, *handover.map(&:last) ].map(&:label).uniq, "each returns the department and nothing else"
      end

      assert_equal %i[sync preview handover], mapped.keys
      mapped.each do |read, asked|
        assert_equal [ [ nil, {} ] ], asked.map { [ it[:level_field_id], it[:mapped_fields].slice("cost_centre") ] }.uniq, "#{read} mapped a refused field"
      end
    end

    should "leave a site alone, rather than blank its country, when the country field goes unchecked" do
      @fields << { "id" => "column_country", "categoryId" => "work", "name" => "Country", "jsonPath" => "work.customColumns.column_country", "type" => "text" }
      @handler.set_fact_provider("site", "hibob", fields: { country: "work.customColumns.column_country" }, effective_on: Date.current)
      employees = @fixture["employees"].deep_dup.each do |employee|
        employee["work"]["customColumns"] = { "column_country" => "AU" }
        (employee["humanReadable"] ||= {})["work"] = (employee.dig("humanReadable", "work") || {}).merge("customColumns" => { "column_country" => "Australia" })
      end
      sync_on_stubbed_http(@fields, @searches, employees:)
      assert_equal [ "Australia" ], org_graph_events.grep(OrgGraph::Events::PersonRecorded).map { it.data[:country] }.uniq
      @recorded = org_graph_events.size

      sync_on_stubbed_http(@fields, @searches, employees:, catalogue_error: Hris::Hibob::Errors::ApiError.new(status: 503, body: "down"))
      @fields.last["categoryId"] = "payroll"
      sync_on_stubbed_http(@fields, @searches, employees:)

      assert_empty new_events.grep(OrgGraph::Events::SiteChanged)
    end

    should "record a newcomer's site, with no country, while the country field is refused" do
      @fields << { "id" => "column_country", "categoryId" => "payroll", "name" => "Country", "jsonPath" => "work.customColumns.column_country", "type" => "text" }
      @handler.set_fact_provider("site", "hibob", fields: { country: "work.customColumns.column_country" }, effective_on: Date.current)
      @recorded = org_graph_events.size

      sync_on_stubbed_http(@fields, @searches)

      recorded = new_events.grep(OrgGraph::Events::PersonRecorded)
      assert_not_empty recorded
      assert recorded.all? { it.data[:site].present? && it.data[:country].nil? }
    end

    should "tell the Org Graph a mappable fact is withheld whenever any part's field is refused" do
      withheld = []
      sync_person = OrgGraph::CommandHandler.instance_method(:sync_person)
      OrgGraph::CommandHandler.define_method(:sync_person) do |person_id, **options|
        withheld << options[:withheld]
        sync_person.bind_call(self, person_id, **options)
      end

      OrgGraph::StructureAggregate::MAPPABLE_FIELDS.each do |fact, parts|
        parts.each do |part|
          @fields << { "id" => "refused_#{part}", "categoryId" => "payroll", "name" => part, "jsonPath" => "payroll.refused.#{part}", "type" => "text" }
          @handler.set_fact_provider(fact, "hibob", fields: { part.to_sym => "payroll.refused.#{part}" }, effective_on: Date.current)
          withheld.clear

          sync_on_stubbed_http(@fields, @searches)

          assert_not_empty withheld
          assert(withheld.all? { it.to_a.include?(fact) }, "#{fact} wasn't withheld when its #{part} field was refused")
        end
      end
    ensure
      OrgGraph::CommandHandler.define_method(:sync_person, sync_person)
    end

    should "keep the issues it found when a later field list can't be read" do
      @tenant.update_hris!(settings: { level_field_id: "payroll.salary.base" })
      sync_on_stubbed_http(@fields, @searches)

      sync_on_stubbed_http({ "error" => "down" }, @searches)

      assert HrisSyncIssue.exists?(kind: "refused_field", setting: "level_field")
    end
  end

  context "a person already forgotten" do
    setup do
      @employees = @fixture["employees"]
    end

    should "stay skipped while HiBob shows them as gone" do
      forgotten = forget_row("bob-003")

      result = build_adapter(@employees).sync_people

      assert_equal 1, result[:forgotten_skipped]
      assert_equal 2, result[:created]
      assert_nil Person.find_by(external_id: "bob-003")
      assert_equal OrgGraph::Forgetting.digest(@tenant, "hibob", "bob-003"), forgotten.reload.forgotten_external_id_digest
    end

    should "stay skipped while a rehire is yet to start" do
      forget_row("bob-001")
      @employees.find { it["id"] == "bob-001" }["work"]["startDate"] = (Date.current + 30).iso8601

      result = build_adapter(@employees).sync_people

      assert_equal 1, result[:forgotten_skipped]
      assert_nil Person.find_by(external_id: "bob-001")
    end

    should "stay skipped while HiBob holds no start date for them" do
      forget_row("bob-001")
      @employees.find { it["id"] == "bob-001" }["work"].delete("startDate")

      result = build_adapter(@employees).sync_people

      assert_equal 1, result[:forgotten_skipped]
      assert_nil Person.find_by(external_id: "bob-001")
    end

    should "not be adopted by a new hire whose email HiBob leaves blank" do
      forgotten = forget_row("bob-003")
      @employees.find { it["id"] == "bob-001" }["email"] = nil

      build_adapter(@employees).sync_people

      assert_nil forgotten.reload.external_id
      assert_nil forgotten.email
    end

    should "come back as a new person, unlinked from the forgotten one, once back at work" do
      forgotten = forget_row("bob-001")

      result = build_adapter(@employees).sync_people

      assert_equal 0, result[:forgotten_skipped]
      rehired = Person.find_by(external_id: "bob-001")
      assert_not_equal forgotten.id, rehired.id
      assert_nil forgotten.reload.forgotten_external_id_digest
      assert forgotten.forgotten?
    end

    should "not write a forgotten manager back into their reports' payloads" do
      forget_row("bob-002")
      manager = @employees.find { it["id"] == "bob-002" }
      manager["isActive"] = false
      manager["internal"] = { "terminationDate" => "2026-10-31" }

      build_adapter(@employees).sync_people

      report = Person.find_by(external_id: "bob-001")
      assert_nil report.hris_raw_data.dig("work", "reportsTo")
      assert_equal "bob-002", @employees.first.dig("work", "reportsTo", "id")
    end

    should "record an employee whose email is not text, and sync the rest" do
      @employees << { "id" => "bob-099", "email" => 42, "displayName" => "Odd One" }

      result = build_adapter(@employees).sync_people

      assert_equal "bob-099", result[:errors].last[:external_id]
      assert Person.exists?(external_id: "bob-001")
    end

    should "refuse to sync, creating nobody, without the forgetting key" do
      forget_row("bob-003")

      OrgGraph::Forgetting.stub(:key, nil) do
        assert_raises(OrgGraph::Forgetting::KeyMissing) { build_adapter(@employees).sync_people }
      end
      assert_equal 1, Person.count
    end
  end

  context "#active_external_ids" do
    should "hold everyone HiBob doesn't mark inactive, a hire yet to start included" do
      ids = @fixture["employees"].map { it["id"].to_s }
      inactive = @fixture["employees"].select { it["isActive"] == false }.map { it["id"].to_s }

      assert_equal ids - inactive, build_adapter(@fixture["employees"]).active_external_ids
      assert_not_empty inactive
    end

    should "refuse an empty response, which would spare nobody" do
      assert_raises(Hris::Hibob::Errors::UnexpectedResponseError) { build_adapter([]).active_external_ids }
    end
  end

  context "#sync_people" do
    should "create new Person records for new employees" do
      adapter = build_adapter(@fixture["employees"])

      result = adapter.sync_people

      assert_equal 3, result[:created]
      assert_equal 0, result[:updated]
      assert_equal 3, Person.count
    end

    should "update existing Person records when attributes change" do
      ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, external_id: "bob-001", email: "alice@example.com",
               name: "Old Name", hris_source: "hibob")
      end

      adapter = build_adapter(@fixture["employees"])
      result = adapter.sync_people

      assert_equal 2, result[:created]
      assert_equal 1, result[:updated]

      person = ActsAsTenant.with_tenant(@tenant) { Person.find_by(external_id: "bob-001") }
      assert_equal "Alice Smith", person.name
      assert_equal "Software Engineer", person.job_title
    end

    should "adopt pre-existing Person records matched by email" do
      ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, external_id: nil, hris_source: nil,
               email: "alice@example.com", name: "Old Alice")
      end

      adapter = build_adapter(@fixture["employees"])
      result = adapter.sync_people

      assert_equal 2, result[:created]
      assert_equal 1, result[:updated]

      ActsAsTenant.with_tenant(@tenant) do
        person = Person.find_by(email: "alice@example.com")
        assert_equal "Alice Smith", person.name
        assert_equal "bob-001", person.external_id
        assert_equal "hibob", person.hris_source
        assert_equal 1, Person.where(email: "alice@example.com").count
      end
    end

    should "not merge a row into a person who holds another HRIS id, and report it" do
      old = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, external_id: "bob-old", hris_source: "hibob", status: "inactive",
               email: "alice@example.com", name: "Alice Before")
      end

      result = build_adapter(@fixture["employees"]).sync_people

      assert_equal [ [ "bob-001", "Email belongs to a person with another HRIS id (bob-old); not merged" ] ],
        result[:errors].map { it.values_at(:external_id, :error) }
      old.reload
      assert_equal [ "bob-old", "inactive", "Alice Before" ], [ old.external_id, old.status, old.name ]
      assert_empty Rails.configuration.event_store.read.stream(stream_of(old)).to_a
    end

    should "resolve manager relationships" do
      adapter = build_adapter(@fixture["employees"])
      adapter.sync_people

      ActsAsTenant.with_tenant(@tenant) do
        alice = Person.find_by(external_id: "bob-001")
        bob = Person.find_by(external_id: "bob-002")

        assert_equal bob, alice.manager
        assert_nil bob.manager
      end
    end

    should "pseudonymise names end to end when the dev whimsifier is enabled" do
      Hris::DevNameWhimsifier.stub(:enabled?, true) do
        adapter = build_adapter(@fixture["employees"])
        adapter.sync_people
      end

      ActsAsTenant.with_tenant(@tenant) do
        alice = Person.find_by(external_id: "bob-001")
        bob = Person.find_by(external_id: "bob-002")

        assert_equal Hris::DevNameWhimsifier.whimsical_name("bob-001"), alice.name
        assert_equal Hris::DevNameWhimsifier.whimsical_name("bob-002"), bob.name
        refute_equal "Alice Smith", alice.name
        assert_equal bob.name.split(" ").last, alice.hris_raw_data.dig("work", "reportsTo", "surname")
        assert_equal "alice@example.com", alice.email
        assert_equal bob, alice.manager
      end
    end

    should "mark inactive employees from HiBob as inactive" do
      adapter = build_adapter(@fixture["employees"])
      adapter.sync_people

      ActsAsTenant.with_tenant(@tenant) do
        charlie = Person.find_by(external_id: "bob-003")
        assert_equal "inactive", charlie.status
      end
    end

    should "deactivate people no longer in HRIS" do
      ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, external_id: "bob-gone", email: "gone@example.com",
               name: "Gone User", hris_source: "hibob", status: "active")
      end

      adapter = build_adapter(@fixture["employees"])
      result = adapter.sync_people

      assert_equal 1, result[:deactivated]

      ActsAsTenant.with_tenant(@tenant) do
        gone = Person.find_by(external_id: "bob-gone")
        assert_equal "inactive", gone.status
      end
    end

    should "not deactivate people from other HRIS sources" do
      ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, external_id: "bamboo-001", email: "bamboo@example.com",
               name: "Bamboo User", hris_source: "bamboohr", status: "active")
      end

      adapter = build_adapter(@fixture["employees"])
      adapter.sync_people

      ActsAsTenant.with_tenant(@tenant) do
        bamboo = Person.find_by(external_id: "bamboo-001")
        assert_equal "active", bamboo.status
      end
    end

    should "be idempotent — running twice produces same result" do
      adapter = build_adapter(@fixture["employees"])
      adapter.sync_people

      adapter2 = build_adapter(@fixture["employees"])
      result2 = adapter2.sync_people

      assert_equal 0, result2[:created]
      assert_equal 0, result2[:updated]
      assert_equal 3, ActsAsTenant.with_tenant(@tenant) { Person.count }
    end

    should "not create User records" do
      user_count = User.count
      adapter = build_adapter(@fixture["employees"])
      adapter.sync_people

      assert_equal user_count, User.count
    end

    should "collect errors for invalid employees without failing the sync" do
      employees = @fixture["employees"] + [
        { "id" => "bob-bad", "email" => "", "firstName" => "", "surname" => "", "isActive" => true }
      ]

      adapter = build_adapter(employees)
      result = adapter.sync_people

      assert_equal 3, result[:created]
      assert result[:errors].any? { |e| e[:external_id] == "bob-bad" }
    end

    should "adopt a pre-existing Person whose email HiBob sends in other case" do
      ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, external_id: nil, hris_source: nil, email: "alice@example.com", name: "Old Alice")
      end
      employees = @fixture["employees"].map { it["email"] == "alice@example.com" ? it.merge("email" => "Alice@Example.com") : it }

      result = build_adapter(employees).sync_people

      assert_equal 1, result[:updated]
      ActsAsTenant.with_tenant(@tenant) { assert_equal "bob-001", Person.find_by(email: "alice@example.com").external_id }
    end

    context "a person whose address HiBob changes" do
      setup do
        @account = create(:user, email: "alice@example.com", provider: "google_oauth2", uid: "google-uid-1")
        ActsAsTenant.with_tenant(@tenant) do
          person = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "bob-001", email: "alice@example.com")
          create(:tenant_user, tenant: @tenant, user: @account, person:)
        end
        @employees = @fixture["employees"].map { it["id"] == "bob-001" ? it.merge("email" => "alice.smith@example.com") : it }
      end

      should "take their login to the new address" do
        build_adapter(@employees).sync_people

        assert_equal "alice.smith@example.com", @account.reload.email
        assert_nil @account.uid
      end

      should "skip and report a person whose address changed while the sync ran, write none of their facts, and try again next sync" do
        person = Person.find_by!(external_id: "bob-001")
        person.update_columns(name: "Old Name", job_title: "Old Title")
        stream = EventStreamNaming.person_stream(person.id, tenant: @tenant)
        events_before = Rails.configuration.event_store.read.stream(stream).count
        claims = Hris::Hibob::EmailClaims.new
        claims.define_singleton_method(:taken?) do |candidate|
          Person.where(id: candidate.id).update_all(email: "elsewhere@example.com") if candidate.id == person.id
          false
        end

        result = Hris::Hibob::EmailClaims.stub(:new, claims) { build_adapter(@employees).sync_people }

        assert_equal [ "bob-001" ], result[:errors].pluck(:external_id)
        assert_match "changed while this was being saved", result[:errors].sole[:error]
        person.reload
        assert_equal [ "elsewhere@example.com", "Old Name", "Old Title" ], [ person.email, person.name, person.job_title ]
        assert_equal events_before, Rails.configuration.event_store.read.stream(stream).count
        assert_equal "alice@example.com", @account.reload.email

        result = build_adapter(@employees).sync_people

        assert_empty result[:errors]
        person.reload
        assert_equal [ "alice.smith@example.com", "Alice Smith", "Software Engineer" ], [ person.email, person.name, person.job_title ]
      end

      should "leave their login alone in a dry run" do
        first_pass_rows(@employees, write: false)

        assert_equal "alice@example.com", @account.reload.email
        assert_equal "google-uid-1", @account.uid
      end
    end

    should "auto-link TenantUsers to Person records by email" do
      user = create(:user, email: "alice@example.com")
      ActsAsTenant.with_tenant(@tenant) do
        create(:tenant_user, tenant: @tenant, user: user, person: nil)
      end

      adapter = build_adapter(@fixture["employees"])
      adapter.sync_people

      ActsAsTenant.with_tenant(@tenant) do
        tu = TenantUser.find_by(user: user)
        assert_not_nil tu.person
        assert_equal "alice@example.com", tu.person.email
      end
    end

    should "leave an account unlinked when another account holds its person" do
      build_adapter(@fixture["employees"]).sync_people
      user = create(:user, email: "alice@example.com")
      account = ActsAsTenant.with_tenant(@tenant) do
        alice = Person.find_by!(email: "alice@example.com")
        create(:tenant_user, tenant: @tenant, person: nil).link_to!(alice, match: :admin)
        create(:tenant_user, tenant: @tenant, user: user, person: nil)
      end

      build_adapter(@fixture["employees"]).sync_people

      assert_nil TenantUser.unscoped.find(account.id).person_id
    end

    should "skip an account that ends before its link, and link the next" do
      build_adapter(@fixture["employees"]).sync_people
      alice_account, bob_account = ActsAsTenant.with_tenant(@tenant) do
        %w[alice bob].map { create(:tenant_user, tenant: @tenant, user: create(:user, email: "#{it}@example.com"), person: nil) }
      end
      alice = ActsAsTenant.with_tenant(@tenant) { Person.find_by!(email: "alice@example.com") }
      held = TenantUser.method(:exists?)
      ending = lambda do |*args, **opts|
        TenantUser.unscoped.where(id: alice_account.id).update_all(user_id: nil, forgotten_at: Time.current) if opts[:person_id] == alice.id
        held.call(*args, **opts)
      end

      TenantUser.stub(:exists?, ending) { build_adapter(@fixture["employees"]).sync_people }

      assert_nil TenantUser.unscoped.find(alice_account.id).person_id
      assert_equal "bob@example.com", TenantUser.unscoped.find(bob_account.id).person.email
      assert_not ActsAsTenant.with_tenant(@tenant) { AccountGrants::Repository.new.reading_locked(&:links) }.key?(alice_account.id)
    end

    should "update last_synced_at on the config" do
      adapter = build_adapter(@fixture["employees"])

      synced_before = @tenant.hris_config.last_synced_at

      adapter.sync_people
      @tenant.reload

      assert_operator @tenant.hris_config.last_synced_at, :>, synced_before
    end

    should "mark the sync as one that recorded upcoming leaving dates, at the same moment" do
      build_adapter(@fixture["employees"]).sync_people

      config = @tenant.reload.hris_config
      assert_equal config.last_synced_at, config.upcoming_leavings_synced_at
      assert config.upcoming_leavings_current?
    end

    should "keep a role mapping an admin changed while the sync ran" do
      adapter = build_adapter(@fixture["employees"])

      # Another request edits the mappings after the adapter read the config.
      elsewhere = Tenant.find(@tenant.id)
      elsewhere.hris_config.map_title("Analytics Lead", framework_role_code: "AE", level_ordinal: 3)
      elsewhere.save!

      adapter.sync_people

      assert_equal "AE", @tenant.reload.hris_config.mapping_for("Analytics Lead")&.framework_role_code
      assert_not_nil @tenant.hris_config.last_synced_at
    end
  end

  context "#read_field" do
    should "ask HiBob for the field beside each current person's id, and read each record" do
      adapter = Hris::Hibob::Adapter.new(@tenant)
      client = Minitest::Mock.new
      employees = [
        { "id" => "3141", "email" => "pi@example.com", "displayName" => "Pi", "work" => { "customColumns" => { "column_team" => "7" } },
          "humanReadable" => { "work" => { "customColumns" => { "column_team" => "Payments" } } } },
        { "id" => "2718", "email" => "e@example.com", "displayName" => "E" },
        { "work" => { "customColumns" => { "column_team" => "9" } } }
      ]
      client.expect(:search_people, employees, fields: %w[root.id root.isActive root.email root.firstName root.surname root.displayName work.startDate work.customColumns.column_team], show_inactive: true)
      hand_in(adapter, client)

      values = adapter.read_field("column_team", kind: :list)

      assert_equal({ "3141" => Hris::FieldValue.new(state: :value, id: "7", label: "Payments"),
                     "2718" => Hris::FieldValue.withheld }, values)
      client.verify
    end

    should "withhold a fact from anyone whose record withholds the fact it travels with" do
      adapter = Hris::Hibob::Adapter.new(@tenant)
      client = Minitest::Mock.new
      employees = [
        { "id" => "3141", "email" => "pi@example.com", "displayName" => "Pi",
          "work" => { "site" => "Sydney", "customColumns" => { "column_country" => "Australia" } } },
        { "id" => "2718", "email" => "e@example.com", "displayName" => "E", "work" => { "customColumns" => { "column_country" => "Australia" } } }
      ]
      client.expect(:search_people, employees, fields: %w[root.id root.isActive root.email root.firstName root.surname root.displayName work.startDate work.customColumns.column_country work.site],
        show_inactive: true)
      hand_in(adapter, client)

      values = adapter.read_field("column_country", kind: :text, alongside: "site")

      assert_equal({ "3141" => Hris::FieldValue.new(state: :value, label: "Australia"),
                     "2718" => Hris::FieldValue.withheld }, values)
      client.verify
    end

    should "read everyone the sync keeps, such as a person on leave, and leave out a leaver" do
      employees = [
        { "id" => "3141", "email" => "pi@example.com", "isActive" => true, "internal" => { "status" => "Inactive" },
          "work" => { "department" => "Sales" } },
        { "id" => "2718", "email" => "e@example.com", "isActive" => false, "work" => { "department" => "Sales" } }
      ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "read a newcomer the sync creates, but not one whose email another HRIS id holds" do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "held@example.com")
      employees = [ { "id" => "3141", "email" => "new@example.com" }, { "id" => "2718", "email" => "Held@example.com" } ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "read only the first of two newcomers who share an email, as the sync creates only the first" do
      employees = [ { "id" => "3141", "email" => "Shared@example.com" }, { "id" => "2718", "email" => "shared@example.com" } ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "follow an email a held person moves to, in the order the sync writes it" do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "old@example.com")
      employees = [ { "id" => "1618", "email" => "new@example.com" },
                    { "id" => "3141", "email" => "old@example.com" },
                    { "id" => "2718", "email" => "new@example.com" } ]

      assert_equal %w[1618 3141], read_department(employees).keys
    end

    should "count an email another row holds, in any case, as held" do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "old@example.com")
      create(:person, tenant: @tenant, email: "new@example.com")
      employees = [ { "id" => "1618", "email" => "New@Example.com" } ]

      assert_empty read_department(employees)
    end

    should "keep a held person's email when HiBob leaves it out" do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "old@example.com")
      employees = [ { "id" => "1618" }, { "id" => "3141", "email" => "old@example.com" } ]

      assert_equal [ "1618" ], read_department(employees).keys
    end

    should "leave out a held person whose new email another row holds, and keep their old one held" do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "old@example.com")
      create(:person, tenant: @tenant, email: "new@example.com")
      employees = [ { "id" => "1618", "email" => "new@example.com" },
                    { "id" => "3141", "email" => "old@example.com" } ]

      assert_empty read_department(employees)
    end

    should "follow an email a leaver moves to, without reading the leaver" do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "old@example.com")
      employees = [ { "id" => "1618", "isActive" => false, "email" => "new@example.com" },
                    { "id" => "3141", "email" => "old@example.com" },
                    { "id" => "2718", "email" => "new@example.com" } ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "leave out a newcomer whose email a new leaver claimed first" do
      employees = [ { "id" => "1618", "isActive" => false, "email" => "shared@example.com" },
                    { "id" => "3141", "email" => "shared@example.com" } ]

      assert_empty read_department(employees)
    end

    should "read a rehired leaver only once their new start date comes" do
      %w[3141 2718].each do |external_id|
        person = create(:person, tenant: @tenant, hris_source: "hibob", external_id:)
        OrgLeaver.create!(tenant: @tenant, person:, left_on: Date.current - 30)
      end
      employees = [ { "id" => "3141", "work" => { "startDate" => (Date.current - 1).iso8601 } },
                    { "id" => "2718", "work" => { "startDate" => (Date.current + 7).iso8601 } } ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "read a leaver the sync adopts by email only once their new start date comes" do
      %w[back@example.com ahead@example.com].each do |email|
        OrgLeaver.create!(tenant: @tenant, person: create(:person, tenant: @tenant, email:), left_on: Date.current - 30)
      end
      employees = [ { "id" => "3141", "email" => "back@example.com", "work" => { "startDate" => (Date.current - 1).iso8601 } },
                    { "id" => "2718", "email" => "ahead@example.com", "work" => { "startDate" => (Date.current + 7).iso8601 } },
                    { "id" => "1618", "email" => "ahead@example.com" } ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "read a leaver back at work with no start date, as the sync returns them on its own date" do
      held = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "3141")
      OrgLeaver.create!(tenant: @tenant, person: held, left_on: Date.current - 30)
      OrgLeaver.create!(tenant: @tenant, person: create(:person, tenant: @tenant, email: "back@example.com"), left_on: Date.current - 30)
      employees = [ { "id" => "3141" }, { "id" => "2718", "email" => "back@example.com" } ]

      assert_equal %w[3141 2718], read_department(employees).keys
    end

    should "read a forgotten person only once they are back at work" do
      forget_row("3141")
      forget_row("2718")
      employees = [ { "id" => "3141", "email" => "pi@example.com", "work" => { "startDate" => (Date.current - 1).iso8601 } },
                    { "id" => "2718", "email" => "e@example.com", "work" => { "startDate" => (Date.current + 7).iso8601 } } ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "let a newcomer take the email of a forgotten leaver" do
      forget_row("1618")
      employees = [ { "id" => "1618", "isActive" => false, "email" => "shared@example.com",
                      "work" => { "startDate" => (Date.current - 1).iso8601 } },
                    { "id" => "3141", "email" => "shared@example.com" } ]

      assert_equal [ "3141" ], read_department(employees).keys
    end

    should "leave out a forgotten person back at work whose email another HRIS id holds" do
      forget_row("3141")
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "taken@example.com")
      employees = [ { "id" => "3141", "email" => "taken@example.com", "work" => { "startDate" => (Date.current - 1).iso8601 } } ]

      assert_empty read_department(employees)
    end
    should "leave out a newcomer with no email or name, as the sync refuses to create them" do
      employees = [ { "id" => "3141", "email" => "", "displayName" => "" }, { "id" => "2718", "email" => "e@example.com" } ]

      assert_equal [ "2718" ], read_department(employees).keys
    end

    should "read the rows it holds without the forgetting key, and refuse only a newcomer it cannot check" do
      create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "held@example.com")
      forget_row("9999")

      OrgGraph::Forgetting.stub(:key, nil) do
        assert_equal [ "1618" ], read_department([ { "id" => "1618", "email" => "held@example.com" } ]).keys
        assert_raises(OrgGraph::Forgetting::KeyMissing) { read_department([ { "id" => "2718", "email" => "e@example.com" } ]) }
      end
    end

    should "keep a held row the sync leaves untouched, though the slim read differs from the payload it stored" do
      held = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "held@example.com")
      held.update_columns(name: "", department: "Sales", hris_raw_data: { "id" => "1618", "work" => { "title" => "Chef" } })
      adapter = Hris::Hibob::Adapter.new(@tenant)
      client = Minitest::Mock.new
      client.expect(:search_people, [ { "id" => "1618", "email" => "held@example.com", "work" => { "department" => "Sales" } } ],
        fields: %w[root.id root.isActive root.email root.firstName root.surname root.displayName work.startDate work.department],
        show_inactive: true)
      hand_in(adapter, client)

      assert_equal [ "1618" ], adapter.read_field("work.department", kind: :text).keys
    end

    should "read a department of any size in the same number of queries, adoptions included" do
      counts = [ 2, 6 ].map do |size|
        employees = Array.new(size) { { "id" => "q#{size}-#{it}", "email" => "q#{size}-#{it}@example.com" } }
        employees.each_with_index do |employee, index|
          # Half the rows are held by HRIS id, half wait to be adopted by email.
          create(:person, tenant: @tenant, hris_source: "hibob", external_id: (employee["id"] if index.even?), email: employee["email"], name: "Person #{employee['id']}")
        end
        queries = 0
        counting = ->(*, payload) { queries += 1 unless payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/) }
        ActiveSupport::Notifications.subscribed(counting, "sql.active_record") do
          adapter = Hris::Hibob::Adapter.new(@tenant)
          client = Minitest::Mock.new
          client.expect(:search_people, employees.map { it.merge("displayName" => "Person #{it['id']}") },
            fields: %w[root.id root.isActive root.email root.firstName root.surname root.displayName work.startDate work.department],
            show_inactive: true)
          hand_in(adapter, client)
          adapter.read_field("work.department", kind: :text)
        end
        queries
      end

      assert_equal counts.first, counts.last
    end

    should "put each value on the row the sync writes it to, adopted by email or held by id" do
      held = create(:person, tenant: @tenant, hris_source: "hibob", external_id: "1618", email: "held@example.com")
      adopted = create(:person, tenant: @tenant, email: "adopt@example.com")
      adapter = Hris::Hibob::Adapter.new(@tenant)
      client = Minitest::Mock.new
      client.expect(:search_people, [ { "id" => "1618", "work" => { "department" => "Sales" } },
                                      { "id" => "3141", "email" => "Adopt@example.com", "work" => { "department" => "Ops" } },
                                      { "id" => "2718", "email" => "new@example.com", "displayName" => "E" } ],
        fields: %w[root.id root.isActive root.email root.firstName root.surname root.displayName work.startDate work.department],
        show_inactive: true)
      hand_in(adapter, client)

      rows = adapter.read_field_rows("work.department", kind: :text)

      assert_equal [ held.id, adopted.id, nil ], rows.map(&:first)
      assert_equal [ "Sales", "Ops", nil ], rows.map { it.last.label }
    end

    should "adopt a row for a later employee with its email, though an earlier one was refused it" do
      adopted = create(:person, tenant: @tenant, email: "adopt@example.com")
      adopted.update_column(:name, "")
      employees = [ { "id" => "3141", "email" => "adopt@example.com" },
                    { "id" => "2718", "email" => "adopt@example.com", "displayName" => "Ada" } ]

      assert_equal [ [ "2718", adopted.id ] ], first_pass_rows(employees, write: false)
      assert_equal [ [ "2718", adopted.id ] ], first_pass_rows(employees, write: true)
    end
  end

  context "#fetch_field_catalogue" do
    setup do
      @fields = hibob_fixture("people_fields_response.json")
      @named_lists = hibob_fixture("named_lists_response.json")
    end

    should "give each field its path, name and kind" do
      catalogue = catalogue_adapter.fetch_field_catalogue.index_by(&:id)

      assert_equal "Employee ID", catalogue["root.id"].name
      assert_predicate catalogue["root.id"], :text?
      assert_predicate catalogue["work.department"], :list?
      assert_predicate catalogue["work.customColumns.column_1700000000002"], :text?
      assert_equal "Squad", catalogue["work.customColumns.column_1700000000001"].name
    end

    should "keep each field's category and HiBob type" do
      catalogue = catalogue_adapter.fetch_field_catalogue.index_by(&:id)

      assert_equal [ "root", "text" ], catalogue["root.id"].then { [ it.category, it.field_type ] }
      assert_equal [ "work", "hierarchy-list" ],
                   catalogue["work.customColumns.column_1700000000001"].then { [ it.category, it.field_type ] }
      assert_equal [ "work", "employee-reference" ], catalogue["work.reportsTo"].then { [ it.category, it.field_type ] }
    end

    should "leave the category and type empty when HiBob sends none" do
      bare = [ { "id" => "work.site", "jsonPath" => "work.site", "name" => "Site", "type" => "" } ]
      client = Minitest::Mock.new
      client.expect(:get_fields, bare)
      adapter = Hris::Hibob::Adapter.new(@tenant)
      adapter.instance_variable_set(:@client, client)

      site = adapter.fetch_field_catalogue.sole

      assert_nil site.category
      assert_nil site.field_type
      assert_not_predicate site, :selectable?
    end

    should "read a field that is neither list nor text as text, since its values have no ids" do
      catalogue = catalogue_adapter.fetch_field_catalogue.index_by(&:id)

      assert_predicate catalogue["work.reportsTo"], :text?
      assert_empty catalogue["work.reportsTo"].values
    end

    should "attach each list field's values from its named list, leaving out archived ones" do
      department = catalogue_adapter.fetch_field_catalogue.find { it.id == "work.department" }

      assert_equal [ Hris::Field::Value.new(id: "201", name: "Engineering") ], department.values
    end

    should "flatten a hierarchy list, dropping an archived value with its children" do
      squad = catalogue_adapter.fetch_field_catalogue.find { it.name == "Squad" }

      assert_equal %w[Payments Checkout Refunds], squad.values.map(&:name)
      assert_equal %w[301 302 303], squad.values.map(&:id)
    end

    should "keep a list field whose named list HiBob did not return, with no values" do
      site = catalogue_adapter.fetch_field_catalogue.find { it.id == "work.site" }

      assert_predicate site, :list?
      assert_empty site.values
    end

    should "leave out an entry with no path" do
      names = catalogue_adapter.fetch_field_catalogue.map(&:name)

      assert_not_includes names, "Field with no path"
      assert_equal 7, names.size
    end

    should "read named lists served as an object keyed by list id, whatever each list calls itself" do
      keyed = @named_lists.to_h { |list| [ list["name"], { "name" => list["name"].titleize, "items" => list["items"] } ] }

      title = catalogue_adapter(named_lists: keyed).fetch_field_catalogue.find { it.id == "work.title" }

      assert_equal [ "Software Engineer", "Engineering Manager" ], title.values.map(&:name)
    end

    should "read a list's entries from values when it has no items" do
      keyed = { "title" => { "values" => [ { "id" => 101, "name" => "Software Engineer" } ] } }

      title = catalogue_adapter(named_lists: keyed).fetch_field_catalogue.find { it.id == "work.title" }

      assert_equal [ Hris::Field::Value.new(id: "101", name: "Software Engineer") ], title.values
    end

    should "keep a list HiBob returned with no entries as a list with no values" do
      @named_lists.first["items"] = []

      title = catalogue_adapter.fetch_field_catalogue.find { it.id == "work.title" }

      assert_empty title.values
    end

    should "leave out a list value with no id, since nothing could refer to it" do
      @named_lists.first["items"] << { "value" => "No id", "name" => "No id", "archived" => false }

      title = catalogue_adapter.fetch_field_catalogue.find { it.id == "work.title" }

      assert_not_includes title.values.map(&:name), "No id"
    end

    should "not ask for named lists when no field is a list" do
      text_only = @fields.reject { Hris::Hibob::Adapter::LIST_TYPES.include?(it["type"]) }
      adapter = Hris::Hibob::Adapter.new(@tenant)
      client = Minitest::Mock.new
      client.expect(:get_fields, text_only)
      adapter.instance_variable_set(:@client, client)

      assert adapter.fetch_field_catalogue.all?(&:text?)
      client.verify
    end

    should "raise when HiBob fails, rather than return no fields" do
      failing = Object.new
      failing.define_singleton_method(:get_fields) { raise Hris::Hibob::Errors::ApiError.new(status: 503, body: "down") }
      adapter = Hris::Hibob::Adapter.new(@tenant)
      adapter.instance_variable_set(:@client, failing)

      assert_raises(Hris::Hibob::Errors::ApiError) { adapter.fetch_field_catalogue }
    end

    should "raise when the fields response is not a list" do
      error = assert_raises(Hris::Hibob::Errors::UnexpectedResponseError) do
        catalogue_adapter(fields: { "error" => "unexpected" }).fetch_field_catalogue
      end
      assert_match "fields", error.message
    end

    should "raise on a named lists body of the wrong shape" do
      [
        "oops",
        [ "department" ],
        { "department" => [ { "id" => 1 } ] },
        { "error" => { "message" => "unavailable" } },
        [ { "name" => "title" } ],
        [ { "name" => "title", "items" => nil } ],
        [ { "name" => "title", "items" => "Software Engineer" } ],
        [ { "name" => "title", "items" => [ "Software Engineer" ] } ]
      ].each do |named_lists|
        assert_raises(Hris::Hibob::Errors::UnexpectedResponseError, named_lists.inspect) do
          catalogue_adapter(named_lists:).fetch_field_catalogue
        end
      end
    end

    should "raise on a fields body holding something other than objects" do
      assert_raises(Hris::Hibob::Errors::UnexpectedResponseError) do
        catalogue_adapter(fields: [ "work.title" ]).fetch_field_catalogue
      end
    end

    should "read a list field whose typeData is not an object as a list with no values" do
      @fields << { "jsonPath" => "work.odd", "name" => "Odd", "type" => "list", "typeData" => "department" }

      odd = catalogue_adapter.fetch_field_catalogue.find { it.id == "work.odd" }

      assert_predicate odd, :list?
      assert_empty odd.values
    end
  end

  context "#sync_people when Espalia holds a fact the sync supplies" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_fact_provider("title", "espalia", effective_on: Date.current)
      end
      @result = build_adapter(@fixture["employees"]).sync_people
    end

    should "report each refused person and finish the rest of the run" do
      people = ActsAsTenant.with_tenant(@tenant) { Person.all.to_a }
      refused = @result[:errors].select { it[:error] == "Espalia supplies title; change it there" }

      assert_equal people.map(&:id).sort, refused.pluck(:person_id).sort
      assert_equal @fixture["employees"].size, @result[:created]
      assert_empty org_graph_events
    end

    should "report each refused person by id alone" do
      people = ActsAsTenant.with_tenant(@tenant) { Person.all.to_a }

      reports = capture_error_reports(RuntimeError) { build_adapter(@fixture["employees"]).sync_people }

      assert_equal people.map { { tenant_id: @tenant.id, person_id: it.id } }.to_set, reports.to_set(&:context)
    end

    should "log a refused person's error by class, location and id, without the values it quotes" do
      people = ActsAsTenant.with_tenant(@tenant) { Person.all.to_a }
      handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      handler.define_singleton_method(:sync_person) { |*, **| raise "Invalid started_on: 2031-02-30" }

      lines = error_report_lines { OrgGraph::CommandHandler.stub(:new, handler) { build_adapter(@fixture["employees"]).sync_people } }

      assert_equal people.map(&:id).sort, lines.map { it[/person_id=(\S+)/, 1] }.sort
      assert(lines.all? { it.include?("class=RuntimeError location=") && !it.include?("message=") && !it.include?("2031") })
    end
  end

  context "#sync_people Org Graph differences (Pass 2b)" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        create(:framework_state)
        e_role = create(:framework_role, code: "E", name: "Software Engineer")
        em_role = create(:framework_role, code: "EM", name: "Engineering Manager", track: "management")
        create(:framework_level, role_id: e_role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
        create(:framework_level, role_id: em_role.role_id, ordinal: 6, code: "EM6", title: "Eng Manager")
      end
      build_adapter(@fixture["employees"]).sync_people
      @people = ActsAsTenant.with_tenant(@tenant) { Person.all.index_by(&:external_id) }
    end

    should "start every person's stream with PersonRecorded on the first sync" do
      @people.each_value do |person|
        events = Rails.configuration.event_store.read.stream(stream_of(person)).to_a
        assert_kind_of OrgGraph::Events::PersonRecorded, events.first, person.external_id
        assert_equal 1, events.size, person.external_id
      end
    end

    should "record the facts as they stood, from HiBob, today" do
      alice = recorded(@people["bob-001"])

      assert_equal "employed", alice[:employment_status]
      assert_equal "Software Engineer", alice[:title]
      assert_equal "5", alice[:level]
      assert_equal @people["bob-002"].id, alice[:manager_id]
      assert_equal "hibob", alice[:provider]
      assert_equal Date.current.iso8601, alice[:effective_on]
    end

    should "mark every Org Graph event as the HRIS sync's, sharing one correlation id" do
      metadata = org_graph_events.map(&:metadata)

      assert(metadata.all? { it[:acting_via] == "hris" })
      assert_equal 1, metadata.map { it[:correlation_id] }.uniq.compact.size
    end

    should "record site, FTE, employment type and start date with the person" do
      alice = recorded(@people["bob-001"])

      assert_equal [ "Melbourne", nil, 1.0, "Permanent", "2023-01-15" ],
        alice.values_at(:site, :country, :fte, :employment_type, :started_on)
    end

    should "record a leaver's termination date" do
      assert_equal "2026-10-31", recorded(@people["bob-003"])[:left_on]
    end

    should "keep a hire HiBob shows active before their start date pending, then join them on it" do
      start = Date.current + 10
      newcomer = @fixture["employees"].first.deep_dup.merge("id" => "bob-005", "email" => "eve@example.com", "displayName" => "Eve Ito")
      newcomer["work"] = newcomer["work"].merge("startDate" => start.iso8601, "reportsTo" => nil)
      employees = @fixture["employees"] + [ newcomer ]

      build_adapter(employees).sync_people
      eve = ActsAsTenant.with_tenant(@tenant) { Person.find_by(external_id: "bob-005") }
      assert_equal "pending", recorded(eve)[:employment_status]

      travel_to(start + 1) { build_adapter(employees).sync_people }
      joined = Rails.configuration.event_store.read.stream(stream_of(eve)).to_a.last
      assert_equal [ OrgGraph::Events::PersonJoined, start.iso8601 ], [ joined.class, joined.data[:effective_on] ]
    end

    should "record a person HiBob shows as inactive as having left" do
      assert_equal "left", recorded(@people["bob-003"])[:employment_status]
    end

    should "record a person who first appears in a later sync" do
      newcomer = @fixture["employees"].first.deep_dup.merge("id" => "bob-004", "email" => "dana@example.com", "displayName" => "Dana Ng")

      result = build_adapter(@fixture["employees"] + [ newcomer ]).sync_people

      assert_equal 1, result[:org_graph_events]
      assert_kind_of OrgGraph::Events::PersonRecorded, org_graph_events.last
    end

    context "for people the Org Graph has recorded" do
      setup do
        @recorded = org_graph_events.size
      end

      should "write no events when nothing changed" do
        result = build_adapter(@fixture["employees"]).sync_people

        assert_empty result[:errors]
        assert_equal 0, result[:org_graph_events]
        assert_equal @recorded, org_graph_events.size
      end

      should "write exactly a TitleChanged from HiBob for a new title" do
        employees = with_employee("bob-001") { |e| e["work"]["title"] = e["humanReadable"]["work"]["title"] = "Staff Engineer" }

        result = build_adapter(employees).sync_people

        event = org_graph_events.last
        assert_equal 1, result[:org_graph_events]
        assert_kind_of OrgGraph::Events::TitleChanged, event
        assert_equal @people["bob-001"].id, event.data[:person_id]
        assert_equal "Staff Engineer", event.data[:title]
        assert_equal "hibob", event.data[:provider]
        assert_equal Date.current.iso8601, event.data[:effective_on]
      end

      should "write a LevelChanged with HiBob's own level label" do
        employees = with_employee("bob-002") { |e| e["humanReadable"]["work"]["customColumns"]["column_test_id"] = "7" }

        build_adapter(employees).sync_people

        assert_equal [ [ OrgGraph::Events::LevelChanged, "7" ] ], new_events.map { |e| [ e.class, e.data[:level] ] }
      end

      should "record a manager the HRIS no longer names, and clear it on the row" do
        employees = with_employee("bob-001") { |e| e["work"]["reportsTo"] = nil }
        assert @people["bob-001"].reload.manager_id

        build_adapter(employees).sync_people

        assert_equal [ [ OrgGraph::Events::ManagerChanged, nil ] ], new_events.map { |e| [ e.class, e.data[:manager_id] ] }
        assert_nil @people["bob-001"].reload.manager_id
      end

      should "keep the manager when HiBob withholds the field or sends one it cannot read" do
        [ ->(e) { e["work"].delete("reportsTo") }, ->(e) { e["work"]["reportsTo"] = "bob-002" },
          ->(e) { e["work"]["reportsTo"] = { "displayName" => "Someone" } } ].each do |withhold|
          result = build_adapter(with_employee("bob-001", &withhold)).sync_people

          assert_empty result[:errors]
          assert_empty new_events
        end
      end

      should "leave the manager uncompared when HiBob names someone Espalia does not know" do
        employees = with_employee("bob-001") { |e| e["work"]["reportsTo"] = { "id" => "bob-999" } }

        build_adapter(employees).sync_people

        assert_empty new_events
      end

      should "leave a fact HiBob omits unchanged, never cleared" do
        employees = with_employee("bob-001") do |e|
          e["work"].delete("title")
          e["humanReadable"]["work"].delete("title")
          e["humanReadable"]["work"]["customColumns"].delete("column_test_id")
        end

        result = build_adapter(employees).sync_people

        assert_empty result[:errors]
        assert_empty new_events
      end

      should "write a self-managed person's other facts and leave the manager uncompared" do
        employees = with_employee("bob-002") do |e|
          e["work"]["reportsTo"] = { "id" => "bob-002" }
          e["work"]["title"] = e["humanReadable"]["work"]["title"] = "Director"
        end

        result = build_adapter(employees).sync_people

        assert_empty result[:errors]
        assert_equal [ OrgGraph::Events::TitleChanged ], new_events.map(&:class)
      end

      should "leave an inactive person's facts uncompared" do
        employees = with_employee("bob-003") { |e| e["work"]["title"] = e["humanReadable"]["work"]["title"] = "Designer" }

        build_adapter(employees).sync_people

        assert_empty new_events
      end

      should "write a PersonLeft once when HiBob shows someone inactive" do
        employees = with_employee("bob-001") { |e| e["isActive"] = false }

        build_adapter(employees).sync_people
        build_adapter(employees).sync_people

        assert_equal [ [ OrgGraph::Events::PersonLeft, @people["bob-001"].id ] ],
          new_events.map { |e| [ e.class, e.data[:person_id] ] }
      end

      should "write a PersonReturned when a leaver is active again" do
        employees = with_employee("bob-003") { |e| e["isActive"] = true }

        result = build_adapter(employees).sync_people

        assert_empty result[:errors]
        assert_equal OrgGraph::Events::PersonReturned, new_events.first&.class
        assert_equal @people["bob-003"].id, new_events.first.data[:person_id]
      end

      should "write a SiteChanged with no country for a new site, and an absent one for a blank site" do
        moved = with_employee("bob-001") { |e| e["work"]["site"] = "Sydney" }
        build_adapter(moved).sync_people
        blank = with_employee("bob-001") { |e| e["work"]["site"] = "" }
        build_adapter(blank).sync_people

        assert_equal [ [ OrgGraph::Events::SiteChanged, "Sydney", nil ], [ OrgGraph::Events::SiteChanged, nil, nil ] ],
          new_events.map { |e| [ e.class, *e.data.values_at(:site, :country) ] }
      end

      should "read cost centre and country from the fields the tenant's mapping names" do
        handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        handler.set_fact_provider("cost_centre", "hibob", fields: { cost_centre: "work.customColumns.column_cc" },
                                                          effective_on: Date.current)
        handler.set_fact_provider("site", "hibob", fields: { country: "address.country" }, effective_on: Date.current)
        @recorded = org_graph_events.size
        employees = with_employee("bob-001") do |e|
          e["work"]["customColumns"] = { "column_cc" => "cc-17" }
          e["address"] = { "country" => "AU" }
          e["humanReadable"]["work"]["customColumns"] = { "column_cc" => "Platform" }
          e["humanReadable"]["address"] = { "country" => "Australia" }
        end

        build_adapter(employees).sync_people

        assert_equal [ [ OrgGraph::Events::CostCentreChanged, "Platform" ], [ OrgGraph::Events::SiteChanged, "Australia" ] ],
          new_events.map { |e| [ e.class, e.data[:cost_centre] || e.data[:country] ] }
      end

      should "write no cost centre for a value it cannot read, as for one HiBob withholds" do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_fact_provider("cost_centre", "hibob",
          fields: { cost_centre: "work.customColumns.column_cc" }, effective_on: Date.current)
        @recorded = org_graph_events.size
        employees = with_employee("bob-001") do |e|
          e["work"]["customColumns"] = { "column_cc" => %w[17 18] }
          e["humanReadable"]["work"]["customColumns"] = { "column_cc" => "Platform, Payments" }
        end

        result = build_adapter(employees).sync_people

        assert_empty result[:errors]
        assert_not new_events.any?(OrgGraph::Events::CostCentreChanged)
      end

      should "request the mapped fields from HiBob" do
        OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_fact_provider("cost_centre", "hibob",
          fields: { cost_centre: "work.customColumns.column_cc" }, effective_on: Date.current)

        adapter = Hris::Hibob::Adapter.new(@tenant)
        adapter.define_singleton_method(:fetch_field_catalogue) do
          [ Hris::Field.new(id: "work.customColumns.column_cc", name: "Cost centre", kind: :text, category: "work", field_type: "text") ]
        end

        assert_includes adapter.send(:client).default_fields, "work.customColumns.column_cc"
      end

      should "write an EmploymentChanged for a new FTE, keeping HiBob's own type label" do
        employees = with_employee("bob-001") do |e|
          e["payroll"]["employment"]["fte"] = 60
          e["humanReadable"]["payroll"]["employment"]["type"] = "Part-time permanent"
        end

        build_adapter(employees).sync_people

        assert_equal [ [ OrgGraph::Events::EmploymentChanged, 0.6, "Part-time permanent" ] ],
          new_events.map { |e| [ e.class, *e.data.values_at(:fte, :employment_type) ] }
      end

      should "leave FTE and type uncompared when HiBob withholds them" do
        employees = with_employee("bob-001") do |e|
          e.delete("payroll")
          e["humanReadable"].delete("payroll")
        end

        result = build_adapter(employees).sync_people

        assert_empty result[:errors]
        assert_empty new_events
      end

      should "write a StartDateChanged when HiBob's start date differs" do
        employees = with_employee("bob-001") { |e| e["work"]["startDate"] = "2023-02-01" }

        build_adapter(employees).sync_people

        assert_equal [ [ OrgGraph::Events::StartDateChanged, "2023-02-01" ] ],
          new_events.map { |e| [ e.class, e.data[:started_on] ] }
      end

      should "date a leaving by HiBob's termination date" do
        employees = with_employee("bob-001") do |e|
          e["isActive"] = false
          e["internal"] = { "terminationDate" => "2026-11-05" }
        end

        build_adapter(employees).sync_people

        assert_equal [ [ OrgGraph::Events::PersonLeft, "2026-11-05" ] ],
          new_events.map { |e| [ e.class, e.data[:effective_on] ] }
      end

      should "raise a held leaving while HiBob dates it before the return, keep it while the date goes unread, and clear it once the two agree" do
        on = ->(days) { (Date.current + days).iso8601 }
        sync = lambda do |days, terminated: nil, inactive: false|
          employees = with_employee("bob-001") do |e|
            e["isActive"] = !(inactive || terminated)
            e["internal"] = { "terminationDate" => on.(terminated) } if terminated
          end
          travel_to((Date.current + days).noon) { build_adapter(employees).sync_people }
        end
        held = -> { HrisSyncIssue.where(kind: "leaving_date_held").pluck(:person_id, :hris_left_on, :held_left_on, :first_seen_on, :last_seen_on) }
        sync.(10, terminated: 10)
        sync.(60)

        sync.(100, terminated: 40)
        assert_equal [ [ @people["bob-001"].id, *[ 40, 100, 100, 100 ].map { Date.current + it } ] ], held.()

        sync.(107, terminated: 45)
        assert_equal [ [ @people["bob-001"].id, *[ 45, 100, 100, 107 ].map { Date.current + it } ] ], held.()

        sync.(108, inactive: true)
        assert_equal [ [ @people["bob-001"].id, *[ 45, 100, 100, 107 ].map { Date.current + it } ] ], held.()

        sync.(110, terminated: 100)
        assert_empty held.()
      end

      should "record a held leaving earlier than HiBob's when HiBob dates it inside a return a marking withdrew" do
        on = ->(days) { (Date.current + days).iso8601 }
        sync = lambda do |days, started: nil, terminated: nil|
          employees = with_employee("bob-001") do |e|
            e["work"]["startDate"] = on.(started) if started
            e["isActive"] = !terminated
            e["internal"] = { "terminationDate" => on.(terminated) } if terminated
          end
          travel_to((Date.current + days).noon) { build_adapter(employees).sync_people }
        end
        sync.(10, terminated: 10)
        sync.(60, started: 60)
        sync.(80, started: 70)
        sync.(100, started: 70, terminated: 90)
        marked_on, today = on.(59), on.(100)
        travel_to((Date.current + 100).noon) do
          OrgGraph::Repository.new.with_person(@people["bob-001"].id) { it.mark_leaving(provider: "espalia", effective_on: marked_on, today:) }
        end

        result = sync.(101, started: 70, terminated: 65)

        assert_empty result[:errors]
        assert_equal [ [ @people["bob-001"].id, Date.current + 65, Date.current + 59 ] ],
          HrisSyncIssue.where(kind: "leaving_date_held").pluck(:person_id, :hris_left_on, :held_left_on)
      end

      should "keep a held leaving when HiBob repeats the termination with no start, after a return the stream holds a rehire start for" do
        on = ->(days) { (Date.current + days).iso8601 }
        sync = lambda do |days, started: nil, terminated: nil, no_start: false|
          employees = with_employee("bob-001") do |e|
            e["work"]["startDate"] = on.(started) if started
            e["work"].delete("startDate") if no_start
            e["isActive"] = !terminated
            e["internal"] = { "terminationDate" => on.(terminated) } if terminated
          end
          travel_to((Date.current + days).noon) { build_adapter(employees).sync_people }
        end
        held = -> { HrisSyncIssue.where(kind: "leaving_date_held").pluck(:person_id, :hris_left_on, :held_left_on, :last_seen_on) }
        sync.(10, terminated: 10)
        sync.(60, started: 60)
        sync.(100, terminated: 40)

        sync.(107, terminated: 40, no_start: true)

        assert_equal [ [ @people["bob-001"].id, *[ 40, 100, 107 ].map { Date.current + it } ] ], held.()
      end

      should "raise a held leaving when HiBob dates it between an earlier spell's start and the rehire start the stream holds" do
        on = ->(days) { (Date.current + days).iso8601 }
        hired_on = with_employee("bob-001") { }.find { it["id"] == "bob-001" }["work"]["startDate"]
        sync = lambda do |days, started: nil, terminated: nil|
          employees = with_employee("bob-001") do |e|
            e["work"]["startDate"] = on.(started) if started
            e["isActive"] = !terminated
            e["internal"] = { "terminationDate" => on.(terminated) } if terminated
          end
          travel_to((Date.current + days).noon) { build_adapter(employees).sync_people }
        end
        sync.(10, terminated: 10)
        sync.(60, started: 60)

        sync.(100, terminated: 40)

        assert_equal on.(60), OrgGraph::Repository.new.load_person(@people["bob-001"].id).recorded_start.to_s
        assert_not_equal on.(60), hired_on
        assert_equal [ [ @people["bob-001"].id, Date.current + 40, Date.current + 100 ] ],
          HrisSyncIssue.where(kind: "leaving_date_held").pluck(:person_id, :hris_left_on, :held_left_on)
      end

      context "when HiBob dates a leaving after the return but before the rehire start the stream holds" do
        setup do
          on = ->(days) { (Date.current + days).iso8601 }
          @sync = lambda do |days, started: nil, terminated: nil, no_start: false|
            employees = with_employee("bob-001") do |e|
              e["work"]["startDate"] = on.(started) if started
              e["work"].delete("startDate") if no_start
              e["isActive"] = !terminated
              e["internal"] = { "terminationDate" => on.(terminated) } if terminated
            end
            travel_to((Date.current + days).noon) { build_adapter(employees).sync_people }
          end
          @held = -> { HrisSyncIssue.where(kind: "leaving_date_held").pluck(:person_id, :hris_left_on, :held_left_on, :last_seen_on) }
          @sync.(10, terminated: 10)
          @sync.(60)
          @sync.(90, started: 80)
        end

        should "raise a held leaving, with the leaving on the sync's day" do
          @sync.(100, terminated: 70)

          assert_equal Date.current + 100, OrgGraph::Repository.new.load_person(@people["bob-001"].id).left_on
          assert_equal [ [ @people["bob-001"].id, *[ 70, 100, 100 ].map { Date.current + it } ] ], @held.()
        end

        should "keep it when HiBob repeats the row, with or without its start" do
          @sync.(100, terminated: 70)
          @sync.(105, terminated: 70)
          @sync.(107, terminated: 70, no_start: true)

          assert_equal [ [ @people["bob-001"].id, *[ 70, 100, 107 ].map { Date.current + it } ] ], @held.()
        end

        should "raise none when HiBob's own start falls after its termination" do
          @sync.(100, started: 80, terminated: 70)

          assert_empty @held.()
        end
      end

      should "raise no held leaving for a termination before the start of someone who never returned" do
        on = ->(days) { (Date.current + days).iso8601 }
        employees = ->(terminated) { with_employee("bob-001") { |e| e["isActive"] = false; e["internal"] = { "terminationDate" => on.(terminated) } } }
        started_on = OrgGraph::Repository.new.load_person(@people["bob-001"].id).recorded_start

        results = [ 10, 20 ].map do |days|
          travel_to((Date.current + days).noon) { build_adapter(employees.((started_on - Date.current).to_i - 5)).sync_people }
        end

        assert_equal [ [], [] ], results.map { it[:errors] }
        assert_empty HrisSyncIssue.where(kind: "leaving_date_held")
      end

      context "when the HRIS connection changes during a sync" do
        setup do
          today = Date.current
          @leaving_on = lambda do |days|
            with_employee("bob-001") do |e|
              e["isActive"] = false
              e["internal"] = { "terminationDate" => (today + days).iso8601 }
            end
          end
          @held = -> { HrisSyncIssue.where(kind: "leaving_date_held").pluck(:person_id) }
          travel_to((Date.current + 10).noon) { build_adapter(@leaving_on.(10)).sync_people }
          travel_to((Date.current + 60).noon) { build_adapter(with_employee("bob-001") { |e| e["isActive"] = true }).sync_people }
        end

        should "record no leaving date read before another account was saved" do
          travel_to((Date.current + 100).noon) do
            adapter = build_adapter(@leaving_on.(40))
            Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
            adapter.sync_people
          end

          assert_empty @held.()
        end

        should "record no leaving date read before the HRIS was disconnected" do
          travel_to((Date.current + 100).noon) do
            adapter = build_adapter(@leaving_on.(40))
            Tenant.find(@tenant.id).disconnect_hris!
            adapter.sync_people
          end

          assert_empty @held.()
        end

        should "still record and clear leaving dates when the sync is turned off mid-run, since that clears none" do
          travel_to((Date.current + 100).noon) do
            adapter = build_adapter(@leaving_on.(40))
            Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false })
            adapter.sync_people
          end
          assert_equal [ @people["bob-001"].id ], @held.()

          @tenant.reload.update_hris!(settings: { sync_enabled: true })
          travel_to((Date.current + 110).noon) do
            adapter = build_adapter(@leaving_on.(100))
            Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false })
            adapter.sync_people
          end
          assert_empty @held.()
        end

        should "keep a leaving date another account's sync recorded when a sync read before that account was saved agrees" do
          travel_to((Date.current + 100).noon) { build_adapter(@leaving_on.(40)).sync_people }
          travel_to((Date.current + 110).noon) do
            adapter = build_adapter(@leaving_on.(100))
            Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
            HrisSyncIssue.record_leaving_date_held(person_id: @people["bob-001"].id, provider: "hibob", hris_left_on: Date.current - 70,
                                                   held_left_on: Date.current - 10)
            adapter.sync_people
          end

          assert_equal [ @people["bob-001"].id ], @held.()
        end

        should "record the leaving date, and clear it once the two agree, while the account stands" do
          travel_to((Date.current + 100).noon) { build_adapter(@leaving_on.(40)).sync_people }
          assert_equal [ @people["bob-001"].id ], @held.()

          travel_to((Date.current + 110).noon) { build_adapter(@leaving_on.(100)).sync_people }
          assert_empty @held.()
        end
      end

      context "when the HRIS connection changes during a sync that reads a later leaving date" do
        setup do
          @leaving_later = with_employee("bob-001") do |e|
            e["isActive"] = false
            e["internal"] = { "terminationDate" => (Date.current + 20).iso8601 }
          end
          @upcoming = -> { new_events.select { it.is_a?(OrgGraph::Events::UpcomingLeavingDateRecorded) } }
        end

        should "record nothing read before another account was saved, the leaving included (#1053)" do
          adapter = build_adapter(@leaving_later)
          Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")
          result = adapter.sync_people

          assert_empty new_events
          assert_operator result[:org_graph_skipped_after_account_change], :>, 0
        end

        should "record no upcoming date read before the HRIS was disconnected" do
          adapter = build_adapter(@leaving_later)
          Tenant.find(@tenant.id).disconnect_hris!
          adapter.sync_people

          assert_empty @upcoming.()
        end

        should "record the upcoming date while the connection stands" do
          build_adapter(@leaving_later).sync_people

          assert_equal [ [ (Date.current + 20).iso8601, @tenant.reload.hris_connection.digest ] ],
                       @upcoming.().map { it.data.values_at(:left_on, :connection_digest) }
        end
      end

      should "leave someone once, on their termination date, when it is the tenant's today but still yesterday in UTC" do
        local_today = Date.current + 3
        @tenant.update!(time_zone: "Pacific/Auckland")
        employees = with_employee("bob-001") do |e|
          e["isActive"] = false
          e["internal"] = { "terminationDate" => local_today.iso8601 }
        end

        early = Time.utc(local_today.year, local_today.month, local_today.day) - 11.hours
        travel_to(early) { build_adapter(employees).sync_people }
        travel_to(early + 1.day) { build_adapter(employees).sync_people }

        assert_equal [ [ OrgGraph::Events::PersonLeft, local_today.iso8601 ] ],
          new_events.map { |e| [ e.class, e.data[:effective_on] ] }
      end

      should "date nothing after the tenant's today when UTC has already moved to the next day" do
        local_today = Date.current + 3
        @tenant.update!(time_zone: "Pacific/Honolulu")
        employees = with_employee("bob-001") do |e|
          e["isActive"] = false
          e["internal"] = { "terminationDate" => (local_today + 1).iso8601 }
        end
        employees = employees.each { it["work"]["title"] = it["humanReadable"]["work"]["title"] = "Staff Engineer" if it["id"] == "bob-002" }

        travel_to(Time.utc(local_today.year, local_today.month, local_today.day) + 32.hours) { build_adapter(employees).sync_people }

        assert_equal [ OrgGraph::Events::PersonLeft, OrgGraph::Events::UpcomingLeavingDateRecorded, OrgGraph::Events::TitleChanged ].to_set,
                     new_events.to_set(&:class)
        assert_equal [ local_today.iso8601 ], new_events.map { it.data[:effective_on] }.uniq
        assert_equal (local_today + 1).iso8601, new_events.find { it.is_a?(OrgGraph::Events::UpcomingLeavingDateRecorded) }.data[:left_on]
      end

      context "when HiBob no longer returns someone" do
        setup do
          @without_bob = @fixture["employees"].reject { it["id"] == "bob-001" }
        end

        should "write a PersonLeft dated by the first sync to miss them, and none on later days" do
          first = build_adapter(@without_bob).sync_people
          second = travel(1.day) { build_adapter(@without_bob).sync_people }

          assert_empty first[:errors]
          assert_equal [ 1, 0 ], [ first[:org_graph_events], second[:org_graph_events] ]
          assert_equal [ [ OrgGraph::Events::PersonLeft, @people["bob-001"].id, Date.current.iso8601, "hibob" ] ],
            new_events.map { |e| [ e.class, *e.data.values_at(:person_id, :effective_on, :provider) ] }
        end

        should "share one correlation id between the leaving and the sync's other changes" do
          employees = with_employee("bob-002") { |e| e["work"]["title"] = e["humanReadable"]["work"]["title"] = "Staff Engineer" }
          build_adapter(employees.reject { it["id"] == "bob-001" }).sync_people

          assert_equal [ OrgGraph::Events::PersonLeft, OrgGraph::Events::TitleChanged ].to_set, new_events.to_set(&:class)
          assert_equal 1, new_events.map { it.metadata[:correlation_id] }.uniq.size
        end

        should "deactivate at once and write the PersonLeft on the next sync when the first write fails" do
          handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          handler.define_singleton_method(:record_absence) { |*, **| raise "event store down" }
          failed = nil
          reports = capture_error_reports(RuntimeError) do
            failed = OrgGraph::CommandHandler.stub(:new, handler) { build_adapter(@without_bob).sync_people }
          end
          retried = travel(1.day) { build_adapter(@without_bob).sync_people }

          assert_equal [ "event store down" ], failed[:errors].map { it[:error] }
          assert_equal [ { tenant_id: @tenant.id, person_id: @people["bob-001"].id } ], reports.map(&:context)
          assert_equal "inactive", @people["bob-001"].reload.status
          assert_empty retried[:errors]
          assert_equal [ [ OrgGraph::Events::PersonLeft, Date.tomorrow.iso8601 ] ],
            new_events.map { |e| [ e.class, e.data[:effective_on] ] }
        end

        should "log a failed leaving by class, location and id, without the values it quotes" do
          handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          handler.define_singleton_method(:record_absence) { |*, **| raise "Invalid left_on: 2031-02-30" }

          lines = error_report_lines { OrgGraph::CommandHandler.stub(:new, handler) { build_adapter(@without_bob).sync_people } }

          assert_match(/class=RuntimeError location=\S+ severity=warning handled=true tenant_id=#{@tenant.id} person_id=#{@people["bob-001"].id}$/, lines.sole)
          assert_no_match(/message=|2031/, lines.sole)
        end

        should "write nothing for a leaver HiBob already showed as inactive" do
          result = travel(1.day) { build_adapter(@fixture["employees"].reject { it["id"] == "bob-003" }).sync_people }

          assert_empty result[:errors]
          assert_empty new_events
        end

        should "write nothing for anyone when HiBob returns nobody" do
          result = build_adapter([]).sync_people

          assert_equal 0, result[:org_graph_events]
          assert_equal 1, result[:errors].size
          assert_empty new_events
        end

        should "write nothing for anyone when the fetch fails" do
          adapter = Hris::Hibob::Adapter.new(@tenant)
          failing = Object.new
          failing.define_singleton_method(:search_people) { |**| raise Hris::Hibob::Errors::ApiError.new(status: 503, body: "down") }
          hand_in(adapter, failing)
          adapter.singleton_class.prepend(PastTheRefusal)

          assert_raises(Hris::Hibob::Errors::ApiError) { adapter.sync_people }
          assert_empty new_events
        end

        should "write a PersonReturned on the same stream when they come back" do
          build_adapter(@without_bob).sync_people
          result = build_adapter(@fixture["employees"]).sync_people

          assert_empty result[:errors]
          assert_equal [ OrgGraph::Events::PersonLeft, OrgGraph::Events::PersonReturned ],
            Rails.configuration.event_store.read.stream(stream_of(@people["bob-001"])).to_a.drop(1).map(&:class)
          assert_equal @people["bob-001"].id, ActsAsTenant.with_tenant(@tenant) { Person.find_by(external_id: "bob-001").id }
        end
      end
    end

    context "once the tenant is cut over to the Org Graph" do
      setup do
        @alice = @people["bob-001"]
      end

      should "leave the title, manager and status to the streams, writing none of them itself" do
        @alice.update_columns(job_title: "Stale", manager_id: nil, status: "inactive")

        result = build_adapter(@fixture["employees"]).sync_people

        assert_empty result[:errors]
        assert_equal [ "Stale", nil, "inactive" ], @alice.reload.slice(:job_title, :manager_id, :status).values
      end

      should "write a new title through its event" do
        employees = with_employee("bob-001") { |e| e["work"]["title"] = e["humanReadable"]["work"]["title"] = "Staff Engineer" }

        build_adapter(employees).sync_people

        assert_equal "Staff Engineer", @alice.reload.job_title
      end

      should "record a leaving for someone HiBob stops returning, which marks them inactive" do
        result = build_adapter(@fixture["employees"].reject { it["id"] == "bob-001" }).sync_people

        assert_equal 1, result[:deactivated]
        assert_kind_of OrgGraph::Events::PersonLeft, Rails.configuration.event_store.read.stream(stream_of(@alice)).last
        assert_equal "inactive", @alice.reload.status
      end

      should "record a leaving even when Espalia holds the title and manager" do
        handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        %w[title manager].each { handler.set_fact_provider(it, "espalia", effective_on: Date.current) }

        result = build_adapter(@fixture["employees"].reject { it["id"] == "bob-001" }).sync_people

        assert_equal 1, result[:deactivated]
        assert_kind_of OrgGraph::Events::PersonLeft, Rails.configuration.event_store.read.stream(stream_of(@alice)).last
        assert_equal "inactive", @alice.reload.status
      end

      should "leave a leaver active and report it when the absence write fails, and offboard them on the next sync" do
        without_alice = @fixture["employees"].reject { it["id"] == "bob-001" }
        handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        handler.define_singleton_method(:record_absence) { |*, **| raise "event store down" }

        failed = OrgGraph::CommandHandler.stub(:new, handler) { build_adapter(without_alice).sync_people }

        assert_equal [ "event store down" ], failed[:errors].map { it[:error] }
        assert_equal 0, failed[:deactivated]
        assert_equal "active", @alice.reload.status

        retried = travel(1.day) { build_adapter(without_alice).sync_people }

        assert_empty retried[:errors]
        assert_equal 1, retried[:deactivated]
        assert_equal "inactive", @alice.reload.status
      end

      should "record a leaving HiBob reports while Espalia holds the title and manager" do
        handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        %w[title manager].each { handler.set_fact_provider(it, "espalia", effective_on: Date.current) }

        result = build_adapter(with_employee("bob-001") { |e| e["isActive"] = false }).sync_people

        assert_not_includes result[:errors].pluck(:person_id), @alice.id
        assert_kind_of OrgGraph::Events::PersonLeft, Rails.configuration.event_store.read.stream(stream_of(@alice)).last
        assert_equal "inactive", @alice.reload.status
      end

      should "create a newcomer HiBob shows as inactive as inactive, even if recording them fails" do
        leaver = @fixture["employees"].first.deep_dup.merge("id" => "bob-004", "email" => "dana@example.com", "isActive" => false)
        failing = Object.new
        def failing.sync_person(*, **) = raise("recording failed")

        result = OrgGraph::CommandHandler.stub(:new, failing) { build_adapter(@fixture["employees"] + [ leaver ]).sync_people }

        assert_includes result[:errors].map { it[:error] }, "recording failed"
        assert_equal "inactive", Person.find_by!(external_id: "bob-004").status
      end

      should "log a failed recording of someone with no stream by class, location and id, without the values it quotes" do
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob", job_title: "Analyst")
        handler = OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        handler.define_singleton_method(:sync_person) { |*, **| raise "FTE must be greater than 0 and at most 1: 1.75" }

        lines = error_report_lines { OrgGraph::CommandHandler.stub(:new, handler) { build_adapter(@fixture["employees"]).sync_people } }

        assert_includes lines.map { it[/person_id=(\S+)/, 1] }, stray.id
        assert(lines.all? { it.include?("class=RuntimeError location=") && !it.include?("message=") && !it.include?("1.75") })
      end

      should "record someone with no stream as having left when HiBob stops returning them" do
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob", job_title: "Analyst")

        result = build_adapter(@fixture["employees"]).sync_people

        assert_empty result[:errors]
        assert_equal [ "left", "Analyst" ], recorded(stray).values_at(:employment_status, :title)
        assert_equal "inactive", stray.reload.status
      end

      should "record someone with no stream as having left while a Structure rebuild has emptied the fact providers" do
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob", job_title: "Analyst", manager: @alice)
        OrgGraph::Projections::Structure.reset!(tenant: @tenant)

        result = build_adapter(@fixture["employees"]).sync_people

        assert_not_includes result[:errors].pluck(:person_id), stray.id
        assert_equal [ "left", "Analyst", @alice.id ], recorded(stray).values_at(:employment_status, :title, :manager_id)
      end

      should "date a leaver with no stream by the termination date their stored HiBob record holds" do
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob", job_title: "Analyst",
                                hris_raw_data: { "id" => "bob-009", "internal" => { "terminationDate" => "2019-03-15" } })

        build_adapter(@fixture["employees"]).sync_people

        assert_equal [ "left", "2019-03-15", "hris_termination_date" ],
                     recorded(stray).values_at(:employment_status, :left_on, :left_on_source)
        assert_equal Date.new(2019, 3, 15), ActsAsTenant.with_tenant(@tenant) { OrgLeaver.find_by(person_id: stray.id).left_on }
      end

      should "date a leaver with no stream and no termination date by the sync, whenever their row last changed" do
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob", job_title: "Analyst")
        stray.update_columns(updated_at: Time.zone.parse("2025-06-30 10:00"))

        build_adapter(@fixture["employees"]).sync_people

        assert_equal [ Date.current.iso8601, "first_recorded" ], recorded(stray).values_at(:left_on, :left_on_source)
      end

      should "pass over a termination date that ended an earlier spell, before their stored start date" do
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob",
                                hris_raw_data: { "work" => { "startDate" => "2024-02-01" }, "internal" => { "terminationDate" => "2019-03-15" } })

        build_adapter(@fixture["employees"]).sync_people

        assert_equal [ Date.current.iso8601, "first_recorded" ], recorded(stray).values_at(:left_on, :left_on_source)
      end

      should "hold a termination date still to come for a leaver with no stream as upcoming, under the sync's account" do
        terminates = (Date.current + 30).iso8601
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob",
                                hris_raw_data: { "internal" => { "terminationDate" => terminates } })

        build_adapter(@fixture["employees"]).sync_people

        assert_equal [ Date.current.iso8601, "first_recorded" ], recorded(stray).values_at(:left_on, :left_on_source)
        held = Rails.configuration.event_store.read.stream(stream_of(stray)).of_type(OrgGraph::Events::UpcomingLeavingDateRecorded).to_a.sole
        assert_equal [ terminates, @tenant.reload.hris_connection.digest ], [ held.data[:left_on].to_s, held.data[:connection_digest] ]
      end

      should "record someone with no stream as having left when Espalia holds their title and manager" do
        handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        %w[title manager].each { handler.set_fact_provider(it, "espalia", effective_on: Date.current) }
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob", job_title: "Analyst", manager: @alice)

        result = build_adapter(@fixture["employees"]).sync_people

        assert_not_includes result[:errors].pluck(:person_id), stray.id
        assert_equal 1, result[:deactivated]
        assert_equal 3, Rails.configuration.event_store.read.stream(stream_of(stray)).count
        assert_operator result[:org_graph_events], :>=, 3
        assert_equal [ "inactive", "Analyst", @alice.id ], stray.reload.values_at(:status, :job_title, :manager_id)
      end

      should "record nothing for a stray leaver when keeping their manager fails, and record them on the next sync" do
        handler = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
        %w[title manager].each { handler.set_fact_provider(it, "espalia", effective_on: Date.current) }
        stray = create(:person, tenant: @tenant, external_id: "bob-009", hris_source: "hibob", job_title: "Analyst", manager: @alice)
        real_new = OrgGraph::CommandHandler.method(:new)
        failing_new = lambda do |**kwargs|
          real_new.call(**kwargs).tap { |h| h.define_singleton_method(:change_manager) { |*, **| raise "manager write failed" } }
        end

        result = OrgGraph::CommandHandler.stub(:new, failing_new) { build_adapter(@fixture["employees"]).sync_people }

        assert_includes result[:errors], { person_id: stray.id, error: "manager write failed" }
        assert_equal 0, Rails.configuration.event_store.read.stream(stream_of(stray)).count
        assert_equal [ "active", "Analyst", @alice.id ], stray.reload.values_at(:status, :job_title, :manager_id)

        build_adapter(@fixture["employees"]).sync_people

        assert_equal [ "inactive", "Analyst", @alice.id ], stray.reload.values_at(:status, :job_title, :manager_id)
      end
    end
  end

  context "#sync_people absence brake" do
    setup do
      @staff = synthetic_employees(10)
      build_adapter(@staff).sync_people
      @recorded = org_graph_events.size
    end

    should "record the held leavings by counts alone, and still stamp the sync" do
      @tenant.hris_config.last_synced_at = nil
      @tenant.save!
      build_adapter(@staff.first(4)).sync_people

      ActsAsTenant.with_tenant(@tenant) do
        assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 },
                     HrisSyncIssue.leavings_held.counts.slice(*HrisSyncIssue::HELD_COUNTS))
      end
      assert @tenant.reload.hris_config.last_synced_at
    end

    should "record no hold, and send no notice, from a response read before another account was saved" do
      adapter = build_adapter(@staff.first(4))
      Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user")

      adapter.sync_people

      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
      assert_not Noticed::Event.where(type: "HrisLeavingsHeldNotifier").exists?([ "params->>'tenant_id' = ?", @tenant.id ])
    end

    should "clear the held leavings once a sync no longer holds" do
      build_adapter(@staff.first(4)).sync_people
      build_adapter(@staff).sync_people

      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "keep the held leavings when a sync under the brake has a leaving refused, and clear them once it is written" do
      build_adapter(@staff.first(4)).sync_people
      refused = ActsAsTenant.with_tenant(@tenant) { Person.find_by(external_id: "syn-9").id }

      result = refusing_absence_of(refused) { build_adapter(@staff.first(9)).sync_people }

      assert_equal [ refused ], result[:errors].pluck(:person_id)
      ActsAsTenant.with_tenant(@tenant) { assert_equal 6, HrisSyncIssue.leavings_held.counts["would_leave"] }

      build_adapter(@staff.first(9)).sync_people

      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "clear the held leavings when a sync under the brake leaves someone the Org Graph has no record of" do
      build_adapter(@staff.first(4)).sync_people
      unrecorded = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-unrecorded", status: "active")
      end

      build_adapter(@staff).sync_people

      ActsAsTenant.with_tenant(@tenant) do
        assert_nil HrisSyncIssue.leavings_held
        assert_equal "inactive", unrecorded.reload.status
      end
    end

    should "keep the held leavings when a sync under the brake cannot record someone the Org Graph has no record of" do
      build_adapter(@staff.first(4)).sync_people
      unrecorded = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-unrecorded", status: "active")
      end
      adapter = build_adapter(@staff)
      adapter.define_singleton_method(:record_as_left) { |*| raise "refused" }

      result = adapter.sync_people

      assert_equal [ unrecorded.id ], result[:errors].pluck(:person_id)
      ActsAsTenant.with_tenant(@tenant) do
        assert HrisSyncIssue.leavings_held, "the leaving it couldn't write stays held"
        assert_equal "active", unrecorded.reload.status
      end
    end

    should "clear the held leavings when a sync under the brake misses someone who had already left" do
      build_adapter(@staff.first(9)).sync_people
      build_adapter(@staff.first(3)).sync_people
      ActsAsTenant.with_tenant(@tenant) { assert_equal 6, HrisSyncIssue.leavings_held.counts["would_leave"] }

      build_adapter(@staff.first(9)).sync_people

      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "keep the held leavings when a rebuild starts after the brake let a sync through, and clear them on the next" do
      build_adapter(@staff.first(4)).sync_people
      adapter = build_adapter(@staff.first(9))
      reads = 0
      adapter.define_singleton_method(:org_graph_writable?) { (reads += 1) == 1 }

      adapter.sync_people

      ActsAsTenant.with_tenant(@tenant) do
        assert HrisSyncIssue.leavings_held
        assert_equal 10, Person.where(status: "active").count, "the rebuild held back the leaving"
      end

      build_adapter(@staff.first(9)).sync_people

      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "mark nobody as left when more than 10% and more than 5 people vanish at once" do
      result = build_adapter(@staff.first(4)).sync_people

      assert_equal 0, result[:deactivated]
      assert_empty new_events
      assert_equal [ "6 of 10 employed people would leave at once (6 missing from HiBob, 0 marked inactive), " \
                     "more than 10% and 5 people, so no one was marked as left. " \
                     "If this is a real change, an admin can let these leavings through once from the HRIS page." ],
        result[:errors].map { it[:error] }
      ActsAsTenant.with_tenant(@tenant) { assert_equal 10, Person.where(status: "active").count }
    end

    should "mark nobody as left when more than 10% and more than 5 people turn inactive at once" do
      result = build_adapter(@staff.each_with_index.map { |e, i| i < 6 ? e.merge("isActive" => false) : e }).sync_people

      assert_empty new_events
      assert_equal [ "6 of 10 employed people would leave at once (0 missing from HiBob, 6 marked inactive), " \
                     "more than 10% and 5 people, so no one was marked as left. " \
                     "If this is a real change, an admin can let these leavings through once from the HRIS page." ],
        result[:errors].map { it[:error] }
      ActsAsTenant.with_tenant(@tenant) { assert_equal 10, Person.where(status: "active").count }
    end

    should "count the people it holds during a rebuild apart from the people it skips" do
      staff = @staff.first(7).each_with_index.map { |e, i| i < 3 ? e.merge("isActive" => false) : e }

      result = while_rebuilding(@tenant, OrgGraph::Projections::Structure) { build_adapter(staff).sync_people }

      assert_equal 6, result[:leavings_held_while_rebuilding], "3 missing and 3 marked inactive"
      assert_equal 4, result[:people_skipped_while_rebuilding], "the rows Pass 2b would write, less those held"
      ActsAsTenant.with_tenant(@tenant) { assert_equal 6, HrisSyncIssue.leavings_held.counts["would_leave"] }
    end

    should "count no held people for a sync during a rebuild the brake lets through" do
      result = while_rebuilding(@tenant, OrgGraph::Projections::Structure) { build_adapter(@staff.first(9)).sync_people }

      assert_equal 0, result[:leavings_held_while_rebuilding]
      assert_equal 10, result[:people_skipped_while_rebuilding], "nine rows and one absent"
    end

    should "keep the held leavings, and the day they were first held, through a sync during a rebuild" do
      build_adapter(@staff.first(4)).sync_people
      first_held = ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.leavings_held.first_seen_on }

      travel 1.day do
        while_rebuilding(@tenant, OrgGraph::Projections::Structure) { build_adapter(@staff).sync_people }
      end

      ActsAsTenant.with_tenant(@tenant) { assert_equal first_held, HrisSyncIssue.leavings_held&.first_seen_on }
    end

    should "count none of the people turned inactive while Espalia holds employment status" do
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_fact_provider("employment_status", "espalia",
                                                                                                    effective_on: Date.current)
      staff = @staff.first(9).each_with_index.map { |e, i| i < 6 ? e.merge("isActive" => false) : e }
      result = build_adapter(staff).sync_people

      assert_empty result[:errors].pluck(:error).grep(/would leave at once/)
      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "count the people who vanish and the people turned inactive against one brake" do
      staff = @staff.first(7).each_with_index.map { |e, i| i < 3 ? e.merge("isActive" => false) : e }
      result = build_adapter(staff).sync_people

      assert_equal 0, result[:deactivated]
      assert_empty new_events.grep(OrgGraph::Events::PersonLeft)
      assert_match(/\A6 of 10 employed people would leave at once \(3 missing from HiBob, 3 marked inactive\)/, result[:errors].sole[:error])
    end

    should "still write the facts of the people staying while the brake holds" do
      staff = @staff.each_with_index.map { |e, i| i < 6 ? e.merge("isActive" => false) : e }
      staff[9] = staff[9].deep_merge("humanReadable" => { "work" => { "title" => "Principal Engineer" } })
      build_adapter(staff).sync_people

      ActsAsTenant.with_tenant(@tenant) { assert_equal "Principal Engineer", Person.find_by(external_id: "syn-9").job_title }
    end

    should "let a confirmed hold's people leave on the next sync, settle it with that run, and hold nothing after" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      adapter = build_adapter(@staff.first(4))

      result = adapter.sync_people

      assert_empty result[:errors]
      assert_equal 6, result[:deactivated]
      ActsAsTenant.with_tenant(@tenant) do
        assert_equal 4, Person.where(status: "active").count
        assert_nil HrisSyncIssue.leavings_held
        confirmation.reload
        assert_equal "applied", confirmation.outcome
        assert_equal [ adapter.instance_variable_get(:@sync_correlation_id) ] * 2,
                     [ confirmation.attempts.sole["correlation_id"], confirmation.settled_correlation_id ]
      end
      assert_empty build_adapter(@staff.first(4)).sync_people[:errors]
    end

    should "apply a confirmation once when the held run brought someone back, settling the run's own counts" do
      returner = synthetic_employees(11).last
      build_adapter(@staff + [ returner.merge("isActive" => false) ]).sync_people
      build_adapter(@staff.first(4) + [ returner ]).sync_people
      confirmation = confirm_held_leavings

      result = build_adapter(@staff.first(4) + [ returner ]).sync_people

      assert_empty result[:errors]
      confirmation.reload
      assert_equal [ "applied", 10 ], [ confirmation.outcome, confirmation.counts["employed"] ]
      assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 11 }, confirmation.settled_counts)
      ActsAsTenant.with_tenant(@tenant) do
        assert_equal 5, Person.where(status: "active").count
        assert_nil HrisSyncIssue.leavings_held
      end
    end

    should "void a confirmation, and hold, when the next sync finds more people missing than were confirmed" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings

      result = build_adapter(@staff.first(2)).sync_people

      assert_equal "voided", confirmation.reload.outcome
      assert_equal({ "would_leave" => 8, "missing" => 8, "inactive" => 0, "employed" => 10 }, confirmation.settled_counts)
      assert_match(/\A8 of 10 employed people would leave at once/, result[:errors].sole[:error])
      ActsAsTenant.with_tenant(@tenant) { assert_equal 10, Person.where(status: "active").count }
    end

    should "leave only the confirmed people when a sync overlapping the confirmed run sees someone else go missing" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      tenant = @tenant
      adapter = build_adapter(@staff.first(4))
      adapter.define_singleton_method(:mirror_structure_levels) do |*args|
        ActsAsTenant.with_tenant(tenant) do
          FactoryBot.create(:person, tenant:, hris_source: "hibob", external_id: "syn-late", status: "active")
        end
        super(*args)
      end

      result = adapter.sync_people

      assert_equal 6, result[:deactivated]
      assert_equal "applied", confirmation.reload.outcome
      ActsAsTenant.with_tenant(@tenant) { assert_equal "active", Person.find_by(external_id: "syn-late").status }
    end

    should "leave a confirmation pending, with no attempt, through a refused sync" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings

      assert_raises(Hris::SyncRefused) { build_adapter(@staff.first(4), past_the_refusal: false).sync_people }

      confirmation.reload
      assert_equal [ "pending", [] ], [ confirmation.outcome, confirmation.attempts ]
    end

    should "keep a confirmation pending, with its attempt, when the run raises in Pass 3, and settle it on the next sync" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings

      OrgGraph::Projections::PeopleColumns.stub(:recorded_person_ids, ->(*) { raise "Pass 3 failed" }) do
        assert_raises(RuntimeError) { build_adapter(@staff.first(4)).sync_people }
      end

      confirmation.reload
      assert_equal [ "pending", 1 ], [ confirmation.outcome, confirmation.attempts.size ]
      ActsAsTenant.with_tenant(@tenant) do
        assert HrisSyncIssue.leavings_held
        assert_equal 4, Person.where(status: "active").count, "Pass 2c wrote the leavings before Pass 3 raised"
      end

      result = build_adapter(@staff.first(4)).sync_people

      assert_empty result[:errors]
      confirmation.reload
      assert_equal [ "attempted", 1 ], [ confirmation.outcome, confirmation.attempts.size ]
      ActsAsTenant.with_tenant(@tenant) do
        assert_nil HrisSyncIssue.leavings_held
        assert_equal 4, Person.where(status: "active").count
      end
    end

    should "settle a confirmation attempted, with nobody left, when its run raised before any leaving and the people came back" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      adapter = build_adapter(@staff.first(4))
      adapter.define_singleton_method(:record_org_graph_differences) { |*| raise "Pass 2b failed" }

      assert_raises(RuntimeError) { adapter.sync_people }
      result = build_adapter(@staff).sync_people

      assert_empty result[:errors]
      confirmation.reload
      assert_equal [ "attempted", 1 ], [ confirmation.outcome, confirmation.attempts.size ]
      ActsAsTenant.with_tenant(@tenant) do
        assert_nil HrisSyncIssue.leavings_held
        assert_equal 10, Person.where(status: "active").count
      end
    end

    should "settle a confirmation attempted with what it wrote, never applied, when one of its leavings is refused" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      refused = ActsAsTenant.with_tenant(@tenant) { Person.find_by(external_id: "syn-9").id }
      adapter = build_adapter(@staff.first(4))

      result = refusing_absence_of(refused) { adapter.sync_people }

      assert_equal [ refused ], result[:errors].pluck(:person_id)
      confirmation.reload
      assert_equal "attempted", confirmation.outcome
      assert_equal({ "would_leave" => 5, "missing" => 5, "inactive" => 0, "employed" => 10 }, confirmation.settled_counts)
      assert_equal adapter.instance_variable_get(:@sync_correlation_id), confirmation.settled_correlation_id
      ActsAsTenant.with_tenant(@tenant) do
        assert HrisSyncIssue.leavings_held, "the leaving it couldn't write stays held"
        assert_equal 5, Person.where(status: "active").count
      end
    end

    should "leave a leaving out of the count when its count fails and rolls it back" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      refused = ActsAsTenant.with_tenant(@tenant) { Person.find_by(external_id: "syn-9").id }
      adapter = build_adapter(@staff.first(4))
      adapter.define_singleton_method(:written_leavings) do |counts, people, written = leavings_written|
        raise "refused" if written.include?(refused)

        super(counts, people, written)
      end

      result = adapter.sync_people

      assert_equal [ refused ], result[:errors].pluck(:person_id)
      confirmation.reload
      assert_equal "attempted", confirmation.outcome
      assert_equal({ "would_leave" => 5, "missing" => 5, "inactive" => 0, "employed" => 10 }, confirmation.settled_counts)
      ActsAsTenant.with_tenant(@tenant) do
        assert HrisSyncIssue.leavings_held, "the leaving it couldn't write stays held"
        assert_equal 5, Person.where(status: "active").count
      end
    end

    should "count only the leavings this run's own events wrote, so one another writer made reads short" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      refused = ActsAsTenant.with_tenant(@tenant) { Person.find_by(external_id: "syn-9").id }
      adapter = build_adapter(@staff.first(4))
      tenant = @tenant
      other = ActsAsTenant.with_tenant(@tenant) { OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM) }
      adapter.define_singleton_method(:apply_confirmed_leavings) do |result|
        ActsAsTenant.with_tenant(tenant) do
          Rails.configuration.event_store.with_metadata(tenant_id: tenant.id, correlation_id: "another-run") do
            other.record_absence(refused, provider: "hibob", effective_on: Date.current)
          end
        end
        super(result)
      end

      refusing_absence_of(refused) { adapter.sync_people }

      confirmation.reload
      assert_equal "attempted", confirmation.outcome
      assert_equal({ "would_leave" => 5, "missing" => 5, "inactive" => 0, "employed" => 10 }, confirmation.settled_counts)
      ActsAsTenant.with_tenant(@tenant) { assert_equal "inactive", Person.find(refused).status }
    end

    should "say the HRIS account changed, not that the confirmation was withdrawn, once another account is saved" do
      build_adapter(@staff.first(4)).sync_people
      confirm_held_leavings
      saving_another = -> { Tenant.find(@tenant.id).update_hris!(service_user_id: "another-service-user") }

      result = voiding_after_first_absence(saving_another) { build_adapter(@staff.first(4)).sync_people }

      assert_match(/\AThe HRIS account changed during this sync, so 1 of 6 confirmed leavings were written/,
                   result[:errors].sole[:error])
    end

    should "write no confirmed leaving after the confirmation is voided between two of them, and carry on with the sync" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      staff = @staff.first(4)
      staff[0] = staff[0].deep_merge("humanReadable" => { "work" => { "title" => "Principal Engineer" } })

      result = voiding_after_first_absence(-> { HrisLeavingsConfirmation.void_pending! }) { build_adapter(staff).sync_people }

      assert_equal 1, new_events.grep(OrgGraph::Events::PersonLeft).size
      assert_match(/withdrawn during this sync, so 1 of 6 confirmed leavings were written/, result[:errors].sole[:error])
      confirmation.reload
      assert_equal [ "attempted", nil ], [ confirmation.outcome, confirmation.settled_counts ]
      assert_equal({ "would_leave" => 1, "missing" => 1, "inactive" => 0, "employed" => 10 }, confirmation.attempts.sole["written"])
      ActsAsTenant.with_tenant(@tenant) do
        assert_equal 9, Person.where(status: "active").count
        assert_equal "Principal Engineer", Person.find_by(external_id: "syn-0").job_title
      end
    end

    should "write no confirmed leaving after a disconnect between two of them" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      tenant = @tenant

      result = voiding_after_first_absence(-> { tenant.reload.disconnect_hris! }) { build_adapter(@staff.first(4)).sync_people }

      assert_equal 1, new_events.grep(OrgGraph::Events::PersonLeft).size
      assert_match(/so 1 of 6 confirmed leavings were written/, result[:errors].sole[:error])
      assert_equal "attempted", confirmation.reload.outcome
      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "write no confirmed leaving after a save replaces the HRIS service user between two of them" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      tenant = @tenant

      result = voiding_after_first_absence(-> { tenant.reload.update_hris!(service_user_id: "svc-new") }) do
        build_adapter(@staff.first(4)).sync_people
      end

      assert_equal 1, new_events.grep(OrgGraph::Events::PersonLeft).size
      assert_match(/so 1 of 6 confirmed leavings were written/, result[:errors].sole[:error])
      assert_equal "attempted", confirmation.reload.outcome
      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "record zero on its attempt when the confirmation is voided after the attempt and before any leaving" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      adapter = build_adapter(@staff.first(4))
      tenant = @tenant
      adapter.define_singleton_method(:hold_leavings?) do |*args, **kwargs|
        super(*args, **kwargs).tap { ActsAsTenant.with_tenant(tenant) { HrisLeavingsConfirmation.void_pending! } }
      end

      result = adapter.sync_people

      assert_empty new_events.grep(OrgGraph::Events::PersonLeft)
      assert_match(/so 0 of 6 confirmed leavings were written/, result[:errors].sole[:error])
      confirmation.reload
      assert_equal "attempted", confirmation.outcome
      assert_equal({ "would_leave" => 0, "missing" => 0, "inactive" => 0, "employed" => 10 }, confirmation.attempts.sole["written"])
    end

    should "keep the count of the leavings it wrote on its attempt when it stops before settling" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      adapter = build_adapter(@staff.first(4))
      adapter.define_singleton_method(:apply_confirmed_leavings) { |_result| raise "the worker stopped" }

      assert_raises(RuntimeError) { adapter.sync_people }

      confirmation.reload
      assert confirmation.pending?
      assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 }, confirmation.attempts.sole["written"])
    end

    should "record what it wrote, and say the HRIS account changed, after a disconnect between the last leaving and settling" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      adapter = build_adapter(@staff.first(4))
      tenant = @tenant
      adapter.define_singleton_method(:apply_confirmed_leavings) do |result|
        tenant.reload.disconnect_hris!
        super(result)
      end

      result = adapter.sync_people

      assert_equal 6, new_events.grep(OrgGraph::Events::PersonLeft).size
      assert_match(/\AThe HRIS account changed during this sync, so 6 of 6 confirmed leavings were written/, result[:errors].sole[:error])
      confirmation.reload
      assert_equal [ "attempted", nil ], [ confirmation.outcome, confirmation.settled_counts ]
      assert_equal({ "would_leave" => 6, "missing" => 6, "inactive" => 0, "employed" => 10 }, confirmation.attempts.sole["written"])
      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end

    should "hold, and write no leaving, when the confirmation is voided before the run records its attempt" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings
      take_for = HrisLeavingsConfirmation.method(:take_for)
      voiding = lambda do |**args|
        take_for.call(**args).tap { HrisLeavingsConfirmation.where(id: confirmation.id).update_all(outcome: "voided", settled_at: Time.current) }
      end

      result = HrisLeavingsConfirmation.stub(:take_for, voiding) { build_adapter(@staff.first(4)).sync_people }

      assert_match(/would leave at once/, result[:errors].sole[:error])
      assert_equal [ "voided", [] ], [ confirmation.reload.outcome, confirmation.attempts ]
      assert_empty new_events.grep(OrgGraph::Events::PersonLeft)
      ActsAsTenant.with_tenant(@tenant) { assert_equal 10, Person.where(status: "active").count }
    end

    should "void a pending confirmation when a sync during a rebuild holds different people" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings

      while_rebuilding(@tenant, OrgGraph::Projections::Structure) { build_adapter(@staff.first(3)).sync_people }

      confirmation.reload
      assert_equal "voided", confirmation.outcome
      assert_equal 7, confirmation.settled_counts["would_leave"]
      ActsAsTenant.with_tenant(@tenant) do
        assert_equal 7, HrisSyncIssue.leavings_held.counts["would_leave"]
        assert_nil HrisLeavingsConfirmation.pending_one
      end
    end

    should "keep a pending confirmation through a sync during a rebuild that holds the same people" do
      build_adapter(@staff.first(4)).sync_people
      confirmation = confirm_held_leavings

      while_rebuilding(@tenant, OrgGraph::Projections::Structure) { build_adapter(@staff.first(4)).sync_people }

      assert_equal [ "pending", [] ], [ confirmation.reload.outcome, confirmation.attempts ]
    end

    should "mark nobody as left from a single short response" do
      short = @staff.first(4)
      client = Hris::Hibob::Client.new(service_user_id: "svc", api_token: "token")
      client.define_singleton_method(:request_with_retry) { |*, **| { "employees" => short } }
      adapter = Hris::Hibob::Adapter.new(@tenant)
      adapter.instance_variable_set(:@client, client)
      adapter.singleton_class.prepend(PastTheRefusal)

      result = adapter.sync_people

      assert_empty new_events
      assert_equal 1, result[:errors].count { it[:error].start_with?("6 of 10 employed people would leave at once") }
    end

    should "run no pass when the response carries a cursor" do
      paged = @staff.first(4)
      client = Hris::Hibob::Client.new(service_user_id: "svc", api_token: "token")
      client.define_singleton_method(:request_with_retry) { |*, **| { "employees" => paged, "cursor" => "next-page-token" } }
      adapter = Hris::Hibob::Adapter.new(@tenant)
      adapter.instance_variable_set(:@client, client)
      adapter.singleton_class.prepend(PastTheRefusal)

      assert_raises(Hris::Hibob::Errors::UnexpectedResponseError) { adapter.sync_people }
      assert_empty new_events
    end

    should "let 5 people turn inactive" do
      result = build_adapter(@staff.each_with_index.map { |e, i| i < 5 ? e.merge("isActive" => false) : e }).sync_people

      assert_empty result[:errors]
      ActsAsTenant.with_tenant(@tenant) { assert_equal 5, Person.where(status: "active").count }
    end

    should "mark them left when no more than 5 vanish" do
      result = build_adapter(@staff.first(5)).sync_people

      assert_empty result[:errors]
      assert_equal 5, result[:deactivated]
      assert_equal [ OrgGraph::Events::PersonLeft ] * 5, new_events.map(&:class)
    end

    should "decide afresh on the next sync" do
      build_adapter(@staff.first(4)).sync_people
      result = build_adapter(@staff.first(9)).sync_people

      assert_empty result[:errors]
      assert_equal 1, result[:deactivated]
      assert_equal [ [ OrgGraph::Events::PersonLeft, "syn-9" ] ],
        new_events.map { |e| [ e.class, ActsAsTenant.with_tenant(@tenant) { Person.find(e.data[:person_id]).external_id } ] }
    end

    should "mark them left when they are no more than 10% of everyone employed" do
      staff = synthetic_employees(60)
      build_adapter(staff).sync_people
      result = build_adapter(staff.drop(6)).sync_people

      assert_empty result[:errors]
      assert_equal 6, result[:deactivated]
    end
  end

  context "#sync_people once Person Development is fed from the Org Graph" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @framework = create(:framework_state)
        @e_role = create(:framework_role, code: "E", name: "Software Engineer")
        @em_role = create(:framework_role, code: "EM", name: "Engineering Manager", track: "management")
        @e_level_5 = create(:framework_level, role_id: @e_role.role_id, ordinal: 5, code: "E5", title: "Senior SWE")
        @em_level_6 = create(:framework_level, role_id: @em_role.role_id, ordinal: 6, code: "EM6", title: "Eng Manager")
        @cycle_id = SecureRandom.uuid_v7
        AssessmentCycles::CommandHandler.new.define_cycle(@cycle_id, @framework.framework_id, "Q1", "regular", 1)
      end
      build_adapter(@fixture["employees"]).sync_people
      @tenant.update!(person_development_fed_at: Time.current)
      OrgGraph::PersonDevelopmentSweepJob.perform_now(@tenant)
      ActsAsTenant.with_tenant(@tenant) do
        @alice = Person.find_by!(external_id: "bob-001")
        @bob = Person.find_by!(external_id: "bob-002")
      end
    end

    should "change nothing when the HRIS still says the same" do
      result = build_adapter(@fixture["employees"]).sync_people

      assert_empty result[:errors]
      assert_empty result[:person_development]
    end

    should "move someone whose title and level both changed with one role change" do
      employees = with_employee("bob-001") do |e|
        e["work"]["title"] = e["humanReadable"]["work"]["title"] = "Engineering Manager"
        e["humanReadable"]["work"]["customColumns"]["column_test_id"] = "6"
      end

      result = build_adapter(employees).sync_people

      assert_equal({ change_role: 1 }, result[:person_development])
      assignment = ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.find_by!(person_id: @alice.id) }
      assert_equal [ @em_role.role_id, @em_level_6.level_id ], [ assignment.role_id, assignment.level_id ]
    end

    should "hold nothing, show no notice and leave nobody when people vanish while Espalia holds employment status" do
      staff = synthetic_employees(10)
      build_adapter(@fixture["employees"] + staff).sync_people
      OrgGraph::PersonDevelopmentSweepJob.perform_now(@tenant)
      vanishing = ActsAsTenant.with_tenant(@tenant) { Person.where(external_id: staff.drop(3).pluck("id")).pluck(:id) }
      assert_equal 7, ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.where(person_id: vanishing).count }
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM).set_fact_provider("employment_status", "espalia",
                                                                                                    effective_on: Date.current)
      @recorded = org_graph_events.size
      development_events = person_development_event_count

      result = build_adapter(@fixture["employees"] + staff.first(3)).sync_people

      assert_empty result[:errors].pluck(:error).grep(/would leave at once/)
      assert_equal 0, result[:deactivated]
      assert_empty new_events
      assert_equal development_events, person_development_event_count
      ActsAsTenant.with_tenant(@tenant) do
        assert_nil HrisSyncIssue.leavings_held
        assert_equal [ "active" ], Person.where(id: vanishing).distinct.pluck(:status)
        assert_equal 7, PersonFrameworkAssignment.where(person_id: vanishing).count
        assert_empty AssessmentCycleEnrollment.where(person_id: vanishing, status: "withdrawn")
      end
    end

    should "withdraw and unassign someone HiBob stops returning" do
      result = build_adapter(@fixture["employees"].reject { it["id"] == "bob-001" }).sync_people

      assert_equal({ withdraw: 1, unassign: 1 }, result[:person_development])
      ActsAsTenant.with_tenant(@tenant) do
        assert_nil PersonFrameworkAssignment.find_by(person_id: @alice.id)
        assert_equal "withdrawn", AssessmentCycleEnrollment.find_by!(cycle_id: @cycle_id, person_id: @alice.id).status
      end
    end

    should "keep the assignment of someone whose title nothing maps to, which the title resolution names" do
      result = build_adapter(with_employee("bob-001") { |e| e["work"]["title"] = e["humanReadable"]["work"]["title"] = "Chief Vibes Officer" }).sync_people

      skipped = ActsAsTenant.with_tenant(@tenant) { Integrations::HrisTitleResolution.new(@tenant.reload).skipped_assignments }

      assert_includes skipped[:unmapped_titles], "Chief Vibes Officer"
      assert_empty result[:person_development]
      assert ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.exists?(person_id: @alice.id) }
    end

    should "clear the manager when HiBob says there is none" do
      result = build_adapter(with_employee("bob-001") { it["work"]["reportsTo"] = nil }).sync_people

      assert_equal({ clear_manager: 1 }, result[:person_development])
      assert_nil PersonDevelopment::CommandHandler.new.load(@alice.id, @framework.framework_id).manager_id
    end

    should "keep the manager when HiBob withholds the field" do
      result = build_adapter(with_employee("bob-001") { it["work"].delete("reportsTo") }).sync_people

      assert_empty result[:person_development]
      assert_equal @bob.id, PersonDevelopment::CommandHandler.new.load(@alice.id, @framework.framework_id).manager_id
    end

    should "leave someone HiBob reports gone while the units rebuild to the next sync's leaving" do
      employees = with_employee("bob-001") { |e| e["isActive"] = false }
      held_back = while_rebuilding(@tenant, OrgGraph::Projections::Structure) { build_adapter(employees).sync_people }

      assert_empty OrgGraph::PersonDevelopmentSweepJob.perform_now(@tenant.reload)
      assert ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.exists?(person_id: @alice.id) }

      replay(@tenant, OrgGraph::Projections::Structure)
      left = build_adapter(employees).sync_people

      assert_equal({ withdraw: 1, unassign: 1 }, left[:person_development])
      assert_not ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.exists?(person_id: @alice.id) }
    end

    should "mark nobody as left, and withdraw and unassign nobody, when HiBob returns nobody" do
      assigned = ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.count }

      result = build_adapter([], past_the_refusal: false).sync_people

      assert_equal 0, result[:deactivated]
      assert_equal [ "HiBob returned nobody, so no one was marked as left" ], result[:errors].map { it[:error] }
      assert_empty result[:person_development]
      ActsAsTenant.with_tenant(@tenant) do
        held = HrisSyncIssue.leavings_held
        assert_equal [ held.counts["employed"], 0 ], [ held.counts["missing"], held.counts["inactive"] ]
        assert_equal "active", @alice.reload.status
        assert_operator assigned, :>, 0
        assert_equal assigned, PersonFrameworkAssignment.count
      end
    end

    should "withdraw and unassign the people of a confirmed hold on the next sync" do
      staff = synthetic_employees(10)
      build_adapter(@fixture["employees"] + staff).sync_people
      OrgGraph::PersonDevelopmentSweepJob.perform_now(@tenant)
      vanishing = ActsAsTenant.with_tenant(@tenant) { Person.where(external_id: staff.drop(3).pluck("id")).pluck(:id) }
      assert_equal 7, ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.where(person_id: vanishing).count }
      assert_match "so no one was marked as left", build_adapter(@fixture["employees"] + staff.first(3)).sync_people[:errors].sole[:error]
      confirm_held_leavings

      result = build_adapter(@fixture["employees"] + staff.first(3)).sync_people

      assert_empty result[:errors]
      assert_equal 7, result[:deactivated]
      assert_equal 7, result[:person_development][:unassign]
      ActsAsTenant.with_tenant(@tenant) do
        assert_equal [ "inactive" ], Person.where(id: vanishing).distinct.pluck(:status)
        assert_empty PersonFrameworkAssignment.where(person_id: vanishing)
      end
    end

    should "withdraw and unassign nobody when the absence brake holds" do
      staff = synthetic_employees(10)
      build_adapter(@fixture["employees"] + staff).sync_people
      assigned = ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.count }

      result = build_adapter(@fixture["employees"] + staff.first(4)).sync_people

      assert_match "so no one was marked as left", result[:errors].sole[:error]
      assert_empty result[:person_development]
      assert_equal assigned, ActsAsTenant.with_tenant(@tenant) { PersonFrameworkAssignment.count }
    end
  end

  context "#sync_people while Person Development is not fed" do
    should "refuse, naming the runbooks, and write nothing" do
      error = assert_raises(Hris::SyncRefused) { build_adapter(@fixture["employees"], past_the_refusal: false).sync_people }

      assert_equal [ Hris::SyncRefused::PERSON_DEVELOPMENT_RUNBOOK ], error.runbooks
      assert_equal 0, Person.count
      assert_empty org_graph_events
      assert_in_delta 1.week.ago, @tenant.reload.hris_config.last_synced_at, 1.minute
    end

    should "refuse before asking HiBob for anyone" do
      adapter = Hris::Hibob::Adapter.new(@tenant)
      adapter.define_singleton_method(:fetch_employees) { flunk "a refused sync fetched the roster" }

      assert_raises(Hris::SyncRefused) { adapter.sync_people }
    end
  end

  context "#sync_people in a fed tenant whose people the Org Graph does not hold" do
    setup do
      @tenant.update_columns(person_development_fed_at: Time.current, org_graph_people_projected_at: nil)
    end

    should "refuse before asking HiBob for anyone, naming the people runbook alone, and write nothing" do
      adapter = Hris::Hibob::Adapter.new(@tenant)
      adapter.define_singleton_method(:fetch_employees) { flunk "a refused sync fetched the roster" }

      error = assert_raises(Hris::SyncRefused) { adapter.sync_people }

      assert_equal [ Hris::SyncRefused::PEOPLE_RUNBOOK ], error.runbooks
      assert_equal 0, Person.count
      assert_empty org_graph_events
    end
  end

  context "a sync while the units are rebuilt" do
    should "write nothing to the Org Graph, so no title or status, counting the people apart from the errors" do
      build_adapter(@fixture["employees"]).sync_people
      employees = @fixture["employees"].reject { it["id"] == "bob-002" }
      alice = employees.find { it["id"] == "bob-001" }
      alice["work"]["title"] = alice["humanReadable"]["work"]["title"] = "Staff Engineer"

      reading = HrisUnitParentProposal.create!(unit_id: SecureRandom.uuid_v7, parent_id: SecureRandom.uuid_v7, first_seen_on: Date.current)

      result = while_rebuilding(@tenant, OrgGraph::Projections::Structure) { build_adapter(employees).sync_people }

      assert_not HrisUnitParentProposal.exists?(reading.id), "a skipped sync breaks the run of two readings"
      assert_empty result[:errors]
      assert_equal 0, result[:org_graph_events]
      assert_equal 3, result[:people_skipped_while_rebuilding], "two people returned and one absent"
      assert_equal "Software Engineer", Person.find_by!(external_id: "bob-001").job_title
      assert_equal "active", Person.find_by!(external_id: "bob-002").status

      replay(@tenant, OrgGraph::Projections::Structure)
      after = build_adapter(employees).sync_people

      assert_empty after[:errors]
      assert_equal 0, after[:people_skipped_while_rebuilding]
      assert_operator after[:org_graph_events], :>=, 2, "the title and the leaving are written once the rebuild ends"
      assert_equal "Staff Engineer", Person.find_by!(external_id: "bob-001").job_title
      assert_equal "inactive", Person.find_by!(external_id: "bob-002").status
    end
  end

  context "a sync while a table its Org Graph events feed is rebuilt" do
    should "write nothing to the Org Graph, count the people as skipped, and write them next sync" do
      build_adapter(@fixture["employees"]).sync_people
      employees = @fixture["employees"].deep_dup
      alice = employees.find { it["id"] == "bob-001" }
      alice["work"]["title"] = alice["humanReadable"]["work"]["title"] = "Staff Engineer"
      before = org_graph_events.size

      result = while_rebuilding(@tenant, OrgGraph::Projections::History) { build_adapter(employees).sync_people }

      assert_empty result[:errors]
      assert_equal 0, result[:org_graph_events]
      assert_equal before, org_graph_events.size
      assert_operator result[:people_skipped_while_rebuilding], :>=, 1

      replay(@tenant, OrgGraph::Projections::History)
      after = build_adapter(employees).sync_people

      assert_empty after[:errors]
      assert_equal 0, after[:people_skipped_while_rebuilding]
      assert_operator after[:org_graph_events], :>=, 1, "the title is written once the rebuild ends"
    end
  end

  context "mirroring a structure level" do
    setup do
      @team_level = SecureRandom.uuid_v7
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      structure.define_taxonomy([ { level_id: @team_level, name: "Team" } ], effective_on: "2026-01-01")
      structure.set_level_provider(@team_level, "hibob", field: "work.department", effective_on: "2026-01-01")
    end

    should "place each person in the unit their record names" do
      adapter = build_adapter(@fixture["employees"])
      adapter.define_singleton_method(:fetch_field_catalogue) { [ Hris::Field.new(id: "work.department", name: "Department", kind: :text, category: "work", field_type: "text") ] }

      adapter.sync_people

      engineering = OrgUnit.live.find_by!(level_id: @team_level, external_ref: "work.department/Engineering")
      alice = Person.find_by!(external_id: "bob-001")
      assert OrgMembership.exists?(person_id: alice.id, unit_id: engineering.id, provider: "hibob")
    end

    should "skip the Org Graph half, never as an error, while the members are rebuilt" do
      adapter = build_adapter(@fixture["employees"])
      adapter.define_singleton_method(:fetch_field_catalogue) { [ Hris::Field.new(id: "work.department", name: "Department", kind: :text, category: "work", field_type: "text") ] }

      reading = HrisUnitParentProposal.create!(unit_id: SecureRandom.uuid_v7, parent_id: SecureRandom.uuid_v7, first_seen_on: Date.current)

      result = while_rebuilding(@tenant, OrgGraph::Projections::Members) { adapter.sync_people }

      assert_empty result[:errors]
      assert_equal @fixture["employees"].size, result[:people_skipped_while_rebuilding]
      assert_not OrgUnit.exists?(level_id: @team_level)
      assert_not HrisUnitParentProposal.exists?(reading.id), "a skipped sync breaks the run of two readings"
    end

    should "mirror nothing when HiBob's field lists can't be read" do
      adapter = build_adapter(@fixture["employees"])
      adapter.define_singleton_method(:fetch_field_catalogue) { raise Hris::Hibob::Errors::ApiError.new(status: 503, body: "secret-body") }

      result = adapter.sync_people

      assert_not OrgUnit.exists?(level_id: @team_level)
      assert(result[:errors].any? { it[:error] == "HiBob's field lists could not be read (Hris::Hibob::Errors::ApiError), so no structure level was mirrored." })
      assert(result[:errors].none? { it[:error].include?("secret-body") })
    end

    should "forget a unit's first parent reading when HiBob's field lists can't be read" do
      unit = SecureRandom.uuid_v7
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .create_unit(unit, "Engineering", level_id: @team_level, provider: "hibob",
                                                                         external_ref: "work.department/Engineering", effective_on: "2026-01-01")
      HrisUnitParentProposal.create!(unit_id: unit, parent_id: SecureRandom.uuid_v7, first_seen_on: Date.new(2026, 11, 12))
      adapter = build_adapter(@fixture["employees"])
      adapter.define_singleton_method(:fetch_field_catalogue) { raise Hris::Hibob::Errors::ApiError.new(status: 503, body: "timeout") }

      adapter.sync_people

      assert_not HrisUnitParentProposal.exists?
    end

    should "forget a refused level's first parent reading, so it needs two readings once its field passes" do
      unit = SecureRandom.uuid_v7
      OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
                                       .create_unit(unit, "Engineering", level_id: @team_level, provider: "hibob",
                                                                         external_ref: "work.department/Engineering", effective_on: "2026-01-01")
      HrisUnitParentProposal.create!(unit_id: unit, parent_id: SecureRandom.uuid_v7, first_seen_on: Date.new(2026, 11, 12))
      adapter = build_adapter(@fixture["employees"])
      adapter.define_singleton_method(:fetch_field_catalogue) { [ Hris::Field.new(id: "work.department", name: "Department", kind: :text, category: "work", field_type: "number") ] }

      adapter.sync_people

      assert_not HrisUnitParentProposal.exists?
    end

    should "forget only the refused level's parent readings while another level is mirrored" do
      structure = OrgGraph::StructureCommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
      region_level, region = SecureRandom.uuid_v7, SecureRandom.uuid_v7
      structure.add_level(region_level, "Region", parent_ids: [], effective_on: "2026-01-01")
      structure.set_level_provider(region_level, "hibob", field: "work.site", effective_on: "2026-01-01")
      structure.create_unit(region, "Europe", level_id: region_level, provider: "hibob", external_ref: "work.site/Europe", effective_on: "2026-01-01")
      HrisUnitParentProposal.create!(unit_id: region, parent_id: SecureRandom.uuid_v7, first_seen_on: Date.new(2026, 11, 12))
      adapter = build_adapter(@fixture["employees"])
      adapter.define_singleton_method(:fetch_field_catalogue) { [ Hris::Field.new(id: "work.department", name: "Department", kind: :text, category: "work", field_type: "text") ] }

      adapter.sync_people

      assert OrgUnit.live.exists?(level_id: @team_level, external_ref: "work.department/Engineering")
      assert_not HrisUnitParentProposal.exists?(unit_id: region)
    end
  end

  private

  def org_graph_events
    settings = [ OrgGraph::Events::FactProviderSet, OrgGraph::Events::LevelProviderSet ]
    Rails.configuration.event_store.read.of_type(OrgGraph::Events.constants.map { OrgGraph::Events.const_get(it) } - settings).to_a
  end

  def new_events
    org_graph_events.drop(@recorded)
  end

  def person_development_event_count
    Rails.configuration.event_store.read.to_a.count { it.class.name.start_with?("PersonDevelopment::") }
  end

  def stream_of(person)
    ActsAsTenant.with_tenant(@tenant) { EventStreamNaming.person_stream(person.id) }
  end

  # @return [Hash] the data of the person's PersonRecorded
  def recorded(person)
    Rails.configuration.event_store.read.stream(stream_of(person)).first.data
  end

  # @param count [Integer]
  # @return [Array<Hash>] active employees with no manager, cloned from bob-002
  def synthetic_employees(count)
    template = @fixture["employees"].find { it["id"] == "bob-002" }
    Array.new(count) { |i| template.deep_dup.merge("id" => "syn-#{i}", "email" => "syn#{i}@example.com") }
  end

  # @param external_id [String]
  # @yieldparam employee [Hash] a copy of that fixture employee, to change
  # @return [Array<Hash>] the fixture employees with the change applied
  def with_employee(external_id)
    @fixture["employees"].deep_dup.each { yield it if it["id"] == external_id }
  end

  # Builds an adapter with a stubbed client that returns the given employees.
  #
  # @param employees [Array<Hash>]
  # @return [Hris::Hibob::Adapter]
  def forget_row(external_id)
    person = create(:person, tenant: @tenant, hris_source: "hibob")
    person.update_columns(name: Person::FORMER_MEMBER, email: nil, forgotten_at: Time.current, status: "inactive",
                          forgotten_external_id_digest: OrgGraph::Forgetting.digest(@tenant, "hibob", external_id))
    person
  end

  # @param employees [Array<Hash>] what HiBob answers, each named unless it says otherwise
  # @return [Hash{String => Hris::FieldValue}] the department read for each
  def read_department(employees)
    named = employees.map { { "displayName" => "Person #{it['id']}" }.merge(it) }
    adapter = Hris::Hibob::Adapter.new(@tenant)
    client = Minitest::Mock.new
    client.expect(:search_people, named, fields: %w[root.id root.isActive root.email root.firstName root.surname root.displayName work.startDate work.department],
      show_inactive: true)
    hand_in(adapter, client)
    values = adapter.read_field("work.department", kind: :text).tap { client.verify }
    assert_equal first_pass_rows(named, write: false), first_pass_rows(named, write: true), "the preview must decide as the sync does"
    values
  end

  # Pass 1's decisions over a response: each person it keeps, beside the row it
  # matched or adopted, or nil for one it creates.
  def first_pass_rows(employees, write:)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    ActsAsTenant.with_tenant(@tenant) do
      held = Person.ids.to_set
      rows = []
      adapter.send(:first_pass, employees, adapter.send(:build_initial_result), write:) do |_, attrs, person|
        rows << [ attrs[:external_id], (person.id if held.include?(person.id)) ]
      end
      rows
    end
  end

  # The sync refuses a tenant the Org Graph does not feed. Most of these tests
  # cover passes that run the same either way, so they sync past the refusal.
  def changing_account_in_pass_2b(employees, change)
    adapter = build_adapter(employees)
    adapter.singleton_class.prepend(Module.new do
      define_method(:record_org_graph_differences) do |*args|
        change.call
        super(*args)
      end
    end)
    adapter.sync_people
  end

  def recorded_in_org_graph?(person)
    Rails.configuration.event_store.read.stream(stream_of(person)).count.positive?
  end

  module PastTheRefusal
    def sync_people = Hris::SyncRefused.stub(:check!, nil) { super }
  end

  # Runs the block with the Org Graph refusing one person's absence.
  def refusing_absence_of(person_id, &)
    real_new = OrgGraph::CommandHandler.method(:new)
    refusing = lambda do |**args|
      real_new.call(**args).tap do |handler|
        handler.define_singleton_method(:record_absence) do |id, **options|
          raise "refused" if id == person_id

          super(id, **options)
        end
      end
    end
    OrgGraph::CommandHandler.stub(:new, refusing, &)
  end

  # Runs the block with `void` called once, inside the first absence the Org Graph records.
  def voiding_after_first_absence(void, &)
    real_new = OrgGraph::CommandHandler.method(:new)
    voided = false
    voiding = lambda do |**args|
      real_new.call(**args).tap do |handler|
        handler.define_singleton_method(:record_absence) do |id, **options|
          super(id, **options).tap { (voided = true) && void.call unless voided }
        end
      end
    end
    OrgGraph::CommandHandler.stub(:new, voiding, &)
  end

  # An admin's confirmation of the tenant's held leavings, as the hold reads.
  def confirm_held_leavings
    ActsAsTenant.with_tenant(@tenant) do
      hold = HrisSyncIssue.leavings_held
      create(:hris_leavings_confirmation, hold_id: hold.id, provider: hold.provider,
                                          counts: hold.counts.slice(*HrisSyncIssue::HELD_COUNTS),
                                          people_digest: hold.held_people_digest, hold_first_seen_on: hold.first_seen_on)
    end
  end

  def build_adapter(employees, past_the_refusal: true)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    mock_client = Minitest::Mock.new
    mock_client.expect(:search_people, employees, show_inactive: true)
    hand_in(adapter, mock_client)
    adapter.singleton_class.prepend(PastTheRefusal) if past_the_refusal
    adapter
  end

  def searched_fields = @searches.flat_map { it["fields"] }

  # Syncs through real clients on a stubbed connection, which answers the
  # field list from `fields` and records each people search body in `searches`.
  def sync_on_stubbed_http(fields, searches, employees: @fixture["employees"], catalogue_error: nil)
    on_stubbed_http(fields, searches, employees:, catalogue_error:, &:sync_people)
  end

  # @param handed_in [Boolean] whether a client built outside the adapter is
  #   handed to it, its field list answered from the same connection
  # @yieldparam adapter [Hris::Hibob::Adapter] whose clients answer from the stubbed connection
  def on_stubbed_http(fields, searches, employees: @fixture["employees"], catalogue_error: nil, handed_in: false)
    stubs = Faraday::Adapter::Test::Stubs.new
    stubs.get("/v1/company/people/fields") { [ 200, { "Content-Type" => "application/json" }, fields ] }
    stubs.get("/v1/company/named-lists") { [ 200, { "Content-Type" => "application/json" }, [] ] }
    stubs.post("/v1/people/search") do |env|
      searches << JSON.parse(env.body)
      [ 200, { "Content-Type" => "application/json" }, { "employees" => employees } ]
    end
    connection = Faraday.new(url: Hris::Hibob::Client::BASE_URL) do |f|
      f.request :json
      f.response :json
      f.response :raise_error
      f.adapter :test, stubs
    end
    build = Hris::Hibob::Client.method(:new)
    on_stubs = ->(**options) { build.call(**options).tap { it.instance_variable_set(:@connection, connection) } }
    adapter = Hris::Hibob::Adapter.new(@tenant)
    adapter.singleton_class.prepend(PastTheRefusal)
    adapter.define_singleton_method(:fetch_field_catalogue) { raise catalogue_error } if catalogue_error
    adapter.instance_variable_set(:@client, on_stubs.call(service_user_id: "outside", api_token: "outside")) if handed_in
    Hris::Hibob::Client.stub(:new, on_stubs) { yield adapter }
  end

  # @param fields [Object] what the stubbed client's get_fields returns
  # @param named_lists [Object] what its get_named_lists returns
  # @return [Hris::Hibob::Adapter]
  def catalogue_adapter(fields: @fields, named_lists: @named_lists)
    adapter = Hris::Hibob::Adapter.new(@tenant)
    client = Minitest::Mock.new
    client.expect(:get_fields, fields)
    client.expect(:get_named_lists, named_lists)
    adapter.instance_variable_set(:@client, client)
    adapter
  end

  # @param name [String] a file under test/fixtures/files/hibob/
  # @return [Object] the parsed JSON
  def hibob_fixture(name)
    JSON.parse(File.read(Rails.root.join("test/fixtures/files/hibob", name)))
  end
end
