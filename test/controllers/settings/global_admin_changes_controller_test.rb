# frozen_string_literal: true

require "test_helper"

class Settings::GlobalAdminChangesControllerTest < ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  setup do
    @tenant = create(:tenant)
    @admin = create(:user, global_admin: true)
    @tenant_admin = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin, role: :member)
      create(:tenant_user, tenant: @tenant, user: @tenant_admin, role: :admin)
    end
  end

  should "show a global admin the changes, a deleted account included" do
    gone = create(:user, global_admin: true)
    gone_id = gone.id
    gone.destroy!
    sign_in @admin

    get settings_global_admin_changes_path

    assert_response :success
    assert_select "#global-admin-changes", text: /#{Regexp.escape(@admin.email)}/
    assert_select "#global-admin-changes", text: /A deleted account \(#{gone_id}\)/
  end

  should "show the audit to a global admin who belongs to no workspace" do
    loner = create(:user, global_admin: true)
    sign_in loner

    get settings_global_admin_changes_path

    assert_response :success
    assert_select "#global-admin-changes", text: /#{Regexp.escape(loner.email)}/
  end

  should "keep the workspace switcher for a global admin in two workspaces" do
    second = create(:tenant, name: "Second workspace")
    ActsAsTenant.with_tenant(second) { create(:tenant_user, tenant: second, user: @admin, role: :member) }
    sign_in @admin

    get settings_global_admin_changes_path

    assert_select "#user-menu", text: /Second workspace/
  end

  should "leave the link out of the menu while a global admin views as a member" do
    member = ActsAsTenant.with_tenant(@tenant) { create(:tenant_user, tenant: @tenant, role: :member) }
    sign_in @admin
    get root_path
    assert_select "#user-menu a", text: "Global admin audit"

    post impersonation_path, params: { tenant_user_id: member.id }
    follow_redirect!
    assert_match(/Viewing as/i, response.body)
    get root_path

    assert_select "#user-menu a", text: "Global admin audit", count: 0
  end

  should "refuse a tenant admin who is not a global admin" do
    sign_in @tenant_admin

    get settings_global_admin_changes_path

    assert_response :redirect
    assert_no_match(/Global admin audit/, response.body)
  end

  should "turn away a visitor who is not signed in" do
    get settings_global_admin_changes_path

    assert_response :redirect
    assert_no_match(/Global admin audit/, response.body)
  end
end
