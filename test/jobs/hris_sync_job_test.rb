# frozen_string_literal: true

require "test_helper"

class HrisSyncJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  context "#perform" do
    should "skip tenants without configured HRIS" do
      tenant = create(:tenant)

      # Should not raise — just returns early
      assert_nothing_raised do
        HrisSyncJob.new.perform(tenant)
      end
    end

    should "discard a refused sync with an error line naming the tenant and the runbook, and nothing else" do
      tenant = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current)
      log = StringIO.new
      adapter = Object.new
      adapter.define_singleton_method(:sync_people) { raise Hris::SyncRefused.for(tenant) }

      Hris::Hibob::Adapter.stub(:new, adapter) do
        with_log_error_messages(false) { with_logger(Logger.new(log)) { HrisSyncJob.perform_now(tenant) } }
      end

      assert_match(/ERROR -- : \[HrisSyncJob\] Sync refused for tenant #{tenant.id}: follow #{Regexp.escape(Hris::SyncRefused::PERSON_DEVELOPMENT_RUNBOOK)}; Hris::SyncRefused$/,
                   log.string)
      assert_nil tenant.reload.hris_first_sync_stopped
      assert_no_enqueued_jobs only: OrgGraph::PersonDevelopmentSweepJob
    end

    should "call sync_people on the HiBob adapter for configured tenants" do
      tenant = create(:tenant, :with_hibob_config)

      mock_adapter = Minitest::Mock.new
      mock_adapter.expect(:sync_people, { created: 0, updated: 0, deactivated: 0, errors: [] })

      Hris::Hibob::Adapter.stub(:new, mock_adapter) do
        HrisSyncJob.new.perform(tenant)
      end

      assert mock_adapter.verify
    end

    should "log how many titles and levels the sync could not assign, naming none of them" do
      tenant = create(:tenant, :with_hibob_config)
      tenant.claim_hris_facts!
      ActsAsTenant.with_tenant(tenant) do
        create(:framework_state)
        em = create(:framework_role, code: "EM", name: "Engineering Manager")
        create(:framework_level, role_id: em.role_id, ordinal: 6, code: "EM6")
        create(:person, tenant:, hris_source: "hibob", name: "Grace Hopper", email: "grace@example.com", job_title: "Analytics Lead")
        alan = create(:person, tenant:, hris_source: "hibob", external_id: "hb-alan", name: "Alan Turing", email: "alan@example.com", job_title: "Engineering Manager")
        OrgGraph::CommandHandler.new(actor: OrgGraph::Authorization::SYSTEM)
          .record_person(alan.id, provider: "hibob", effective_on: "2026-01-05", employment_status: "employed", level: "9")
      end
      log = StringIO.new

      Hris::Hibob::Adapter.stub(:new, Struct.new(:sync_people).new({ created: 0, updated: 0, deactivated: 0, errors: [] })) do
        with_logger(Logger.new(log)) { HrisSyncJob.new.perform(tenant) }
      end

      assert_match(/Titles that cannot be assigned for tenant #{tenant.id}, counted: unmapped_titles=1 missing_levels=1$/, log.string)
      assert_no_match(/Analytics Lead|"EM"|Grace|Alan|@example\.com/, log.string)
    end

    should "sweep Person Development after the sync only once the tenant is fed" do
      tenant = create(:tenant, :with_hibob_config)
      result = { created: 0, updated: 0, deactivated: 0, errors: [] }
      adapter = Struct.new(:sync_people).new(result)

      Hris::Hibob::Adapter.stub(:new, adapter) do
        assert_no_enqueued_jobs(only: OrgGraph::PersonDevelopmentSweepJob) { HrisSyncJob.new.perform(tenant) }

        tenant.update!(person_development_fed_at: Time.current)
        assert_enqueued_with(job: OrgGraph::PersonDevelopmentSweepJob) { HrisSyncJob.new.perform(tenant) }
      end
    end

    should "report a tenant left with a member and no admitted admin once, by tenant id, and not again on the next sync" do
      tenant = create(:tenant, :with_hibob_config)
      ActsAsTenant.with_tenant(tenant) do
        create(:tenant_user, tenant:, role: :admin, person: create(:person, tenant:, status: "inactive"))
        create(:tenant_user, tenant:, person: create(:person, tenant:))
      end
      adapter = Struct.new(:sync_people).new({ created: 0, updated: 0, deactivated: 0, errors: [] })
      reported = []
      report = ->(error, **options) { reported << [ error, options ] if error.is_a?(HrisSyncIssue::NoAdmin) }

      Hris::Hibob::Adapter.stub(:new, adapter) do
        Rails.error.stub(:report, report) { 2.times { HrisSyncJob.new.perform(tenant) } }
      end

      assert_equal({ tenant_id: tenant.id }, reported.sole.last[:context])
      assert ActsAsTenant.with_tenant(tenant) { HrisSyncIssue.exists?(kind: "no_admin") }
    end

    should "still sweep, and say so, when it cannot list the unassignable titles" do
      tenant = create(:tenant, :with_hibob_config, person_development_fed_at: Time.current)
      log = StringIO.new
      refusing = Object.new.tap { it.define_singleton_method(:skipped_assignments) { raise ActiveRecord::StatementInvalid, "secret detail" } }

      Hris::Hibob::Adapter.stub(:new, Struct.new(:sync_people).new({ created: 0, updated: 0, deactivated: 0, errors: [] })) do
        Integrations::HrisTitleResolution.stub(:new, refusing) do
          assert_enqueued_with(job: OrgGraph::PersonDevelopmentSweepJob) do
            with_logger(Logger.new(log)) { HrisSyncJob.new.perform(tenant) }
          end
        end
      end

      assert_match(/Could not list unassignable titles for tenant #{tenant.id}: ActiveRecord::StatementInvalid$/, log.string)
      assert_no_match(/secret detail/, log.string)
    end

    should "say it skipped the unassignable titles while the Org Graph's history is rebuilt" do
      tenant = create(:tenant, :with_hibob_config, person_development_fed_at: Time.current)
      log = StringIO.new
      rebuilding = Object.new.tap { it.define_singleton_method(:skipped_assignments) { raise ProjectionVersion::Rebuilding } }

      Hris::Hibob::Adapter.stub(:new, Struct.new(:sync_people).new({ created: 0, updated: 0, deactivated: 0, errors: [] })) do
        Integrations::HrisTitleResolution.stub(:new, rebuilding) do
          with_logger(Logger.new(log)) { HrisSyncJob.new.perform(tenant) }
        end
      end

      assert_match(/Skipped listing unassignable titles for tenant #{tenant.id}: the Org Graph's history is being rebuilt$/, log.string)
    end

    should "log a refused first sync and drop it, so the next scheduled sync tries again" do
      tenant = create(:tenant, :with_hibob_config)
      refusing = Object.new.tap { it.define_singleton_method(:sync_people) { raise Hris::SyncRefused.first_sync("the Org Graph would change manager_id for 1 person") } }
      log = StringIO.new

      Hris::Hibob::Adapter.stub(:new, refusing) do
        with_log_error_messages(false) { with_logger(Logger.new(log)) { assert_nothing_raised { HrisSyncJob.perform_now(tenant) } } }
      end

      assert_match(/Sync refused for tenant #{tenant.id}: follow #{Regexp.escape(Hris::SyncRefused::FIRST_SYNC_RUNBOOK)}; Hris::SyncRefused$/, log.string)
      assert_no_match(/manager_id/, log.string)
      assert_equal "refused", tenant.reload.hris_first_sync_stopped
    end

    should "add the refusal's reason to the line while config.x.log_error_messages is on" do
      tenant = create(:tenant, :with_hibob_config)
      refusing = Object.new.tap { it.define_singleton_method(:sync_people) { raise Hris::SyncRefused.first_sync("the Org Graph would change manager_id for 1 person") } }
      log = StringIO.new

      Hris::Hibob::Adapter.stub(:new, refusing) do
        with_log_error_messages(true) { with_logger(Logger.new(log)) { HrisSyncJob.perform_now(tenant) } }
      end

      assert_match(/Sync refused for tenant #{tenant.id}: follow #{Regexp.escape(Hris::SyncRefused::FIRST_SYNC_RUNBOOK)}; Hris::SyncRefused: .*manager_id for 1 person/, log.string)
    end

    should "try a first sync that must wait again later" do
      tenant = create(:tenant, :with_hibob_config)
      waiting = Object.new.tap { it.define_singleton_method(:sync_people) { raise Hris::SyncDeferred } }

      Hris::Hibob::Adapter.stub(:new, waiting) do
        assert_enqueued_with(job: HrisSyncJob, args: [ tenant ]) { HrisSyncJob.perform_now(tenant) }
      end
      assert_nil tenant.reload.hris_config.first_sync_stopped
    end

    should "fail where it can be seen when a later sync meets a rebuild" do
      tenant = create(:tenant, :with_hibob_config)
      rebuilding = Object.new.tap { it.define_singleton_method(:sync_people) { raise ProjectionVersion::Rebuilding } }

      Hris::Hibob::Adapter.stub(:new, rebuilding) do
        assert_no_enqueued_jobs { assert_raises(ProjectionVersion::Rebuilding) { HrisSyncJob.perform_now(tenant) } }
      end
    end

    should "note for the HRIS page a first sync that waited out its tries" do
      tenant = create(:tenant, :with_hibob_config)
      waiting = Object.new.tap { it.define_singleton_method(:sync_people) { raise Hris::SyncDeferred } }
      job = HrisSyncJob.new(tenant)
      job.exception_executions = { [ Hris::SyncDeferred ].to_s => 5 }

      Hris::Hibob::Adapter.stub(:new, waiting) do
        with_logger(Logger.new(StringIO.new)) { assert_no_enqueued_jobs { job.perform_now } }
      end

      assert_equal "waited", tenant.reload.hris_first_sync_stopped
      assert tenant.hris_config.first_sync_stopped_at
    end
  end

  context "a first sync that ends on an error" do
    setup { @tenant = create(:tenant, :with_hibob_config) }

    should "note it as failed and still raise an error the job does not handle" do
      Hris::Hibob::Adapter.stub(:new, raising(ArgumentError.new("Ada Lovelace"))) do
        assert_raises(ArgumentError) { HrisSyncJob.perform_now(@tenant) }
      end

      assert_equal "failed", @tenant.reload.hris_first_sync_stopped
      assert @tenant.hris_config.first_sync_stopped_at
    end

    [ [ Hris::Hibob::Errors::ApiError.new(status: 503, body: nil), 3 ], [ Hris::Hibob::Errors::RateLimitError.new, 5 ] ].each do |error, attempts|
      should "note #{error.class.name.demodulize} as failed only once its tries run out, and still raise it" do
        Hris::Hibob::Adapter.stub(:new, raising(error)) do
          assert_enqueued_with(job: HrisSyncJob) { HrisSyncJob.perform_now(@tenant) }
          assert_nil @tenant.reload.hris_first_sync_stopped

          job = HrisSyncJob.new(@tenant)
          job.exception_executions = { [ error.class ].to_s => attempts - 1 }
          assert_no_enqueued_jobs(only: HrisSyncJob) { assert_raises(error.class) { job.perform_now } }
        end

        assert_equal "failed", @tenant.reload.hris_first_sync_stopped
      end
    end

    should "note a refused key as its own stop and still drop the job" do
      Hris::Hibob::Adapter.stub(:new, raising(Hris::Hibob::Errors::AuthenticationError.new)) do
        with_logger(Logger.new(StringIO.new)) { assert_nothing_raised { HrisSyncJob.perform_now(@tenant) } }
      end

      assert_equal "key_refused", @tenant.reload.hris_first_sync_stopped
    end

    should "note nothing for a tenant past its first sync" do
      @tenant.update!(org_graph_people_projected_at: Time.current)

      Hris::Hibob::Adapter.stub(:new, raising(ArgumentError.new("boom"))) { assert_raises(ArgumentError) { HrisSyncJob.perform_now(@tenant) } }

      assert_nil @tenant.reload.hris_config.first_sync_stopped
    end

    should "still raise the sync's own error when the note fails, and report the note's" do
      reported = []
      @tenant.define_singleton_method(:note_hris_first_sync_stopped!) { |*| raise ActiveRecord::Deadlocked }
      Rails.error.stub(:report, ->(error, **) { reported << error.class }) do
        Hris::Hibob::Adapter.stub(:new, raising(ArgumentError.new("boom"))) { assert_raises(ArgumentError) { HrisSyncJob.perform_now(@tenant) } }
      end

      assert_equal [ ActiveRecord::Deadlocked ], reported
    end
  end

  private

  def raising(error) = Object.new.tap { it.define_singleton_method(:sync_people) { raise error } }

  def with_logger(logger)
    original = Rails.logger
    Rails.logger = logger
    yield
  ensure
    Rails.logger = original
  end
end
