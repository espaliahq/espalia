# frozen_string_literal: true

require "test_helper"

class TenantHrisConnectionTest < ActiveSupport::TestCase
  setup { @tenant = create(:tenant, :with_hibob_config) }

  def rotated(**credentials) = Tenant.find(@tenant.id).tap { it.update_hris!(**credentials) }.hris_connection

  should "name the same account after a new API token for the same service user" do
    before = @tenant.hris_connection

    assert_equal before.digest, rotated(api_token: "tok-rotated").digest
  end

  should "let a sync that began before a new API token keep writing, and stop one that began before another service user" do
    began = Tenant.find(@tenant.id)

    rotated(api_token: "tok-rotated")
    assert Tenant.find(@tenant.id).hris_syncs_as?(began)

    rotated(service_user_id: "svc-other")
    assert_not Tenant.find(@tenant.id).hris_syncs_as?(began)
  end

  should "name another account once the service user changes" do
    assert_not rotated(service_user_id: "svc-other").names?(@tenant.hris_connection.digest)
  end

  should "match the digest a release before this one stored for the current account, and no other" do
    legacy = @tenant.hris_connection.legacy_digest
    current = Tenant.find(@tenant.id).hris_connection

    assert current.names?(current.digest)
    assert current.names?(legacy)
    assert_not rotated(service_user_id: "svc-other").names?(legacy)
    assert_not current.names?(nil)
  end

  should "keep matching a stored legacy digest through every new API token, and no longer once the service user changes" do
    legacy = @tenant.hris_connection.legacy_digest

    rotated(api_token: "tok-rotated")
    assert rotated(api_token: "tok-rotated-again").names?(legacy)
    assert_not rotated(service_user_id: "svc-other").names?(legacy)
  end
end
