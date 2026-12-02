# frozen_string_literal: true

require "test_helper"

# Without the wrapping test transaction, a refused cut-over is a real top-level
# rollback, which is where Rails puts the cut-over's unsaved stamp back on the
# tenant the job then notes the refusal on.
class Hris::FirstSyncRefusedRollbackTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup { @tenant = create(:tenant, :with_hibob_config) }

  teardown do
    TenantSettingChange.unscoped.where(tenant_id: @tenant.id).delete_all
    Tenant.where(id: @tenant.id).delete_all
  end

  should "note a refused first sync for the HRIS page after a real rollback" do
    refused = OrgGraph::PeopleCutover::Report.new(recorded: [], failed: [ :someone ], differences: {}, applied: false, left_on_sources: [])
    stamps_then_refuses = lambda do |tenant, **|
      Object.new.tap { it.define_singleton_method(:run) { |apply:| tenant.update!(org_graph_people_projected_at: Time.current) && refused } }
    end

    Hris::Hibob::Adapter.stub(:new, adapter_finding_nobody) do
      OrgGraph::PeopleCutover.stub(:new, stamps_then_refuses) do
        assert_nothing_raised { HrisSyncJob.perform_now(@tenant) }
      end
    end

    saved = Tenant.find(@tenant.id)
    assert_equal "refused", saved.hris_first_sync_stopped
    assert_nil saved.org_graph_people_projected_at
  end

  private

  def adapter_finding_nobody
    client = Minitest::Mock.new
    client.expect(:search_people, [], show_inactive: true)
    Hris::Hibob::Adapter.new(@tenant).tap { it.instance_variable_set(:@client, client) }
  end
end
