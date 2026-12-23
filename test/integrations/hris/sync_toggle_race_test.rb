# frozen_string_literal: true

require "test_helper"

# A sync and a settings save at once, so each must see the other's committed rows.
class Hris::SyncToggleRaceTest < ActiveSupport::TestCase
  include TwoConnectionRace

  self.use_transactional_tests = false

  class Adapter < Hris::BaseAdapter
    def provider_name = "hibob"
  end

  setup do
    @tenant = create(:tenant, :with_hibob_config)
    ActsAsTenant.with_tenant(@tenant) do
      3.times { |i| create(:person, tenant: @tenant, hris_source: "hibob", external_id: "syn-#{i}", status: "active") }
    end
    @began = Tenant.find(@tenant.id)
  end

  teardown { purge(@tenant) unless @writers_unconfirmed }

  should "record no hold, and send no notice, once the sync is turned off while a run records one" do
    outcomes = race(first: -> { Tenant.find(@tenant.id).update_hris!(settings: { sync_enabled: false }) },
                    second: -> { Adapter.new(@began).send(:record_empty_response) })

    assert_equal %i[committed committed], outcomes
    assert_nothing_held
  end

  should "record no hold once another account is saved while a run records one" do
    outcomes = race(first: -> { Tenant.find(@tenant.id).update_hris!(api_token: "another-account-token") },
                    second: -> { Adapter.new(@began).send(:record_empty_response) })

    assert_equal %i[committed committed], outcomes
    assert_nothing_held
  end

  private

  def assert_nothing_held
    ActsAsTenant.with_tenant(@tenant) { assert_not HrisSyncIssue.exists?(kind: "leavings_held") }
    assert_not Noticed::Event.where(type: "HrisLeavingsHeldNotifier").exists?([ "params->>'tenant_id' = ?", @tenant.id ])
  end
end
