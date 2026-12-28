# frozen_string_literal: true

require "test_helper"

class Tenant::HrisConnectionsControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @admin_user = create(:user, password: "password123")
    @member_user = create(:user, password: "password123")
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin_user, role: :admin)
      create(:tenant_user, tenant: @tenant, user: @member_user, role: :member)
    end
  end

  CATALOGUE = [ [ "work.customColumns.column_9", "work", "list" ], [ "payroll.salary", "payroll", "currency" ] ]
              .map { |id, category, field_type| Hris::Field.new(id:, name: id, kind: :text, category:, field_type:) }

  # Answers the catalogue as an adapter would; reading anyone's value fails the test.
  FakeAdapter = Struct.new(:error) do
    include Hris::SelectableField

    def catalogue_id(field_id) = field_id
    def field_catalogue = error ? raise(error) : CATALOGUE
    def read_field(*, **) = raise("read a value")
  end

  # Asking the HRIS anything fails the test.
  class UnaskedAdapter
    def selectable_field!(*) = raise("asked the HRIS")
  end

  def connect!
    @tenant.update_hris!(settings: { provider: "hibob" }, service_user_id: "svc-1", api_token: "tok-old")
  end

  def connection(overrides = {})
    { hris_connection: { provider: "hibob", service_user_id: "svc-1", api_token: "tok-secret",
                         webhook_secret: "", sync_enabled: "1" }.merge(overrides) }
  end

  context "as a tenant admin" do
    setup { sign_in @admin_user }

    should "save settings and credentials in one write" do
      connect!

      Hris::BaseAdapter.stub(:for, FakeAdapter.new) do
        patch tenant_hris_connection_path, params: connection(level_field_id: "work.customColumns.column_9")
      end

      assert_redirected_to tenant_integration_path("hris")
      @tenant.reload
      assert_equal "hibob", @tenant.hris_config.provider
      assert_equal "work.customColumns.column_9", @tenant.hris_config.level_field_id
      assert @tenant.hris_config.sync_enabled?
      assert_equal "svc-1", @tenant.hris_secrets.service_user_id
      assert_equal "tok-secret", @tenant.hris_secrets.api_token
      assert_nil @tenant.hris_secrets.webhook_secret
    end

    should "save nothing when the level field is one a level may not read" do
      connect!

      Hris::BaseAdapter.stub(:for, FakeAdapter.new) do
        patch tenant_hris_connection_path, params: connection(level_field_id: "payroll.salary")
      end

      assert_response :unprocessable_content
      assert_includes response.body, "Choose a work field of a list or text type."
      @tenant.reload
      assert_nil @tenant.hris_config.level_field_id
      assert_equal "tok-old", @tenant.hris_secrets.api_token
      assert_not @tenant.hris_config.sync_enabled?
    end

    should "save nothing when the HRIS's field list can't be read" do
      connect!

      Hris::BaseAdapter.stub(:for, FakeAdapter.new(Hris::Hibob::Errors::ApiError.new(status: 503, body: "a body"))) do
        patch tenant_hris_connection_path, params: connection(level_field_id: "work.customColumns.column_9")
      end

      assert_response :unprocessable_content
      assert_includes response.body, "the level field can&#39;t be checked"
      assert_not_includes response.body, "a body"
      assert_nil @tenant.reload.hris_config.level_field_id
    end

    should "refuse a level field before the HRIS is connected" do
      patch tenant_hris_connection_path, params: connection(level_field_id: "work.customColumns.column_9")

      assert_response :unprocessable_content
      assert_includes response.body, "Save the connection first, then choose its level field."
      assert_nil @tenant.reload.hris_secrets.api_token
    end

    should "save credentials without asking the HRIS when the level field is unchanged" do
      connect!
      @tenant.update_hris!(settings: { level_field_id: "payroll.salary" })

      Hris::BaseAdapter.stub(:for, UnaskedAdapter.new) do
        patch tenant_hris_connection_path, params: connection(level_field_id: "payroll.salary")
      end

      assert_redirected_to tenant_integration_path("hris")
      assert_equal "tok-secret", @tenant.reload.hris_secrets.api_token
    end

    should "keep the stored level field when the form posts none, as when its picker failed to render" do
      @tenant.update_hris!(settings: { level_field_id: "work.customColumns.column_9" })

      patch tenant_hris_connection_path, params: { hris_connection: connection[:hris_connection].except(:level_field_id) }

      assert_equal "work.customColumns.column_9", @tenant.reload.hris_config.level_field_id
    end

    should "clear the level field when the form posts None" do
      @tenant.update_hris!(settings: { level_field_id: "work.customColumns.column_9" })

      Hris::BaseAdapter.stub(:for, UnaskedAdapter.new) do
        patch tenant_hris_connection_path, params: connection(level_field_id: "")
      end

      assert_nil @tenant.reload.hris_config.level_field_id
    end

    should "keep a stored credential when its field is blank" do
      @tenant.update_hris!(service_user_id: "svc-1", api_token: "tok-secret")

      patch tenant_hris_connection_path, params: connection(service_user_id: "", api_token: "")

      secrets = @tenant.reload.hris_secrets
      assert_equal "svc-1", secrets.service_user_id
      assert_equal "tok-secret", secrets.api_token
    end

    should "re-render the page with the message when the settings do not validate" do
      patch tenant_hris_connection_path, params: connection(provider: "workday")

      assert_response :unprocessable_content
      assert_includes response.body, "The connection could not be saved."
      assert_includes response.body, "Provider is not included in the list"
      assert_nil @tenant.reload.hris_config.provider
    end

    should "never echo a stored credential" do
      @tenant.update_hris!(service_user_id: "svc-1", api_token: "tok-secret", webhook_secret: "hook-secret")

      get tenant_integration_path("hris")

      assert_response :success
      assert_includes response.body, "Stored"
      assert_includes response.body, "Leave blank to keep the stored value."
      assert_not_includes response.body, "tok-secret"
      assert_not_includes response.body, "hook-secret"
      assert_not_includes response.body, "svc-1"
    end
  end

  context "DELETE as a tenant admin" do
    setup { sign_in @admin_user }

    should "disconnect: credentials gone, sync off, mappings kept" do
      @tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true },
                           service_user_id: "svc-1", api_token: "tok-secret")

      delete tenant_hris_connection_path

      assert_redirected_to tenant_integration_path("hris")
      @tenant.reload
      assert_nil @tenant.hris_credentials
      assert_not @tenant.hris_config.sync_enabled?
      assert_equal "hibob", @tenant.hris_config.provider
    end

    should "clear what the absence brake held" do
      @tenant.update_hris!(settings: { provider: "hibob", sync_enabled: true }, service_user_id: "svc-1", api_token: "tok-secret")
      ActsAsTenant.with_tenant(@tenant) do
        HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 7, inactive: 0, employed: 40)
      end

      delete tenant_hris_connection_path

      ActsAsTenant.with_tenant(@tenant) { assert_nil HrisSyncIssue.leavings_held }
    end
  end

  context "as a tenant member" do
    should "be denied" do
      sign_in @member_user

      patch tenant_hris_connection_path, params: connection

      assert_redirected_to root_path
      assert_equal "You are not authorized to perform this action.", flash[:alert]
      assert_nil @tenant.reload.hris_config.provider
    end

    should "be denied the disconnect" do
      sign_in @member_user
      @tenant.update_hris!(service_user_id: "svc-1", api_token: "tok-secret")

      delete tenant_hris_connection_path

      assert_redirected_to root_path
      assert @tenant.reload.hris_secrets.complete?
    end
  end

  context "signed out" do
    should "be sent to sign in" do
      patch tenant_hris_connection_path, params: connection

      assert_redirected_to new_user_session_path
    end
  end
end
