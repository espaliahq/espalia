# frozen_string_literal: true

require "test_helper"

class HrisSyncAllTenantsJobTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  should "sync a fed tenant when the sync refuses another" do
    refused = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current)
    fed = create(:tenant, :with_hibob_config, org_graph_people_projected_at: Time.current, person_development_fed_at: Time.current)
    [ refused, fed ].each { it.hris_config.last_synced_at = 1.week.ago; it.save! }
    synced = []
    log = StringIO.new

    Hris::Hibob::Adapter.stub(:new, ->(tenant, **) { checking_adapter(tenant, synced) }) do
      with_logger(Logger.new(log)) { perform_enqueued_jobs(only: HrisSyncJob) { HrisSyncAllTenantsJob.perform_now } }
    end

    assert_includes synced, fed.id
    assert_not_includes synced, refused.id
    assert_match(/Sync refused for tenant #{refused.id}: follow #{Regexp.escape(Hris::SyncRefused::PERSON_DEVELOPMENT_RUNBOOK)}; Hris::SyncRefused\b/, log.string)
  end

  private

  def checking_adapter(tenant, synced)
    Object.new.tap do |adapter|
      adapter.define_singleton_method(:sync_people) do
        Hris::SyncRefused.check!(tenant)
        synced << tenant.id
        { created: 0, updated: 0, deactivated: 0, person_development: {}, errors: [] }
      end
    end
  end

  def with_logger(logger)
    original = Rails.logger
    Rails.logger = logger
    yield
  ensure
    Rails.logger = original
  end
end
