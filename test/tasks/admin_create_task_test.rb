# frozen_string_literal: true

require "test_helper"
require "rake"

class AdminCreateTaskTest < ActiveSupport::TestCase
  include AccountMembershipHelpers

  setup do
    Rails.application.load_tasks if Rake::Task.tasks.empty?
    Rake::Task["admin:create"].reenable
  end

  def create_mcp_token(user)
    app = Mcp::Application.create!(name: "Client", redirect_uri: "https://client.example/cb", scopes: "read", confidential: false)
    Mcp::AccessToken.create!(application: app, resource_owner_id: user.id, tenant_id: create(:tenant).id, scopes: "read", expires_in: 3600)
  end

  def run_task(**vars)
    old = vars.keys.index_with { ENV[it] }
    vars.each { |key, value| ENV[key] = value }
    capture_io { Rake::Task["admin:create"].invoke }.first
  ensure
    Rake::Task["admin:create"].reenable
    old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  should "promote an existing user, keeping their password when none is given" do
    user = member(create(:user, email: "member@example.com", password: "old-password-1", password_confirmation: "old-password-1", global_admin: false))

    output = run_task("EMAIL" => "Member@example.com ", "PASSWORD" => nil)

    assert user.reload.global_admin?
    assert user.valid_password?("old-password-1")
    assert_includes output, "existing password stands"
  end

  should "promote the existing account for a mixed-case, padded address, creating none" do
    user = member(create(:user, email: "member@example.com", global_admin: false))

    assert_no_difference -> { User.count } do
      run_task("EMAIL" => "  MEMBER@Example.com ", "PASSWORD" => nil)
    end

    assert user.reload.global_admin?
  end

  should "promote an existing user and change their password" do
    user = member(create(:user, email: "member@example.com", password: "old-password-1", password_confirmation: "old-password-1", global_admin: false))

    run_task("EMAIL" => "member@example.com", "PASSWORD" => "new-password-2")

    assert user.reload.global_admin?
    assert user.valid_password?("new-password-2")
  end

  should "end a member's MCP access when it changes their password, and keep it when it doesn't" do
    user = member(create(:user, email: "member@example.com", password: "old-password-1", password_confirmation: "old-password-1"))
    kept = create_mcp_token(user)

    run_task("EMAIL" => "member@example.com", "PASSWORD" => nil)
    assert_not kept.reload.revoked?

    run_task("EMAIL" => "member@example.com", "PASSWORD" => "new-password-2")
    assert kept.reload.revoked?
  end

  should "end an outstanding reset link when it changes a member's password" do
    user = member(create(:user, email: "member@example.com", password: "old-password-1", password_confirmation: "old-password-1"))
    link = user.send_reset_password_instructions

    run_task("EMAIL" => "member@example.com", "PASSWORD" => "new-password-2")

    assert_nil user.reload.reset_password_token
    reset = User.reset_password_by_token(reset_password_token: link, password: "taken-over-3", password_confirmation: "taken-over-3")
    assert_not reset.errors.empty?
    assert user.reload.valid_password?("new-password-2")
  end

  should "keep an outstanding reset link when no password is given" do
    user = member(create(:user, email: "member@example.com", password: "old-password-1", password_confirmation: "old-password-1"))
    user.send_reset_password_instructions

    run_task("EMAIL" => "member@example.com", "PASSWORD" => nil)

    assert_not_nil user.reload.reset_password_token
  end

  should "create a global admin" do
    output = run_task("EMAIL" => "new-admin@example.com", "PASSWORD" => "new-password-2")

    user = User.find_by!(email: "new-admin@example.com")
    assert user.global_admin?
    assert user.valid_password?("new-password-2")
    assert_includes output, "Created global admin new-admin@example.com."
  end

  context "the audit" do
    should "record a promotion and a new admin as admin_task" do
      user = member(create(:user, email: "member@example.com"))

      run_task("EMAIL" => "member@example.com", "PASSWORD" => nil)
      run_task("EMAIL" => "new-admin@example.com", "PASSWORD" => "new-password-2")

      created = User.find_by!(email: "new-admin@example.com")
      assert_equal [ [ true, "admin_task" ] ], GlobalAdminChange.where(user_id: user.id).pluck(:global_admin, :source)
      assert_equal [ [ true, "admin_task" ] ], GlobalAdminChange.where(user_id: created.id).pluck(:global_admin, :source)
    end

    should "record nothing when the account is already an admin" do
      create(:user, email: "member@example.com", global_admin: true)

      assert_no_difference -> { GlobalAdminChange.count } do
        run_task("EMAIL" => "member@example.com", "PASSWORD" => "new-password-2")
      end
    end
  end

  context "an account no tenant holds" do
    setup do
      @user = create(:user, email: "unheld@example.com", password: "old-password-1", password_confirmation: "old-password-1")
    end

    should "be refused without a password, and left as it was" do
      assert_raises(SystemExit) { run_task("EMAIL" => "unheld@example.com", "PASSWORD" => nil) }

      assert_not @user.reload.global_admin?
      assert @user.valid_password?("old-password-1")
    end

    should "be promoted with the operator's password, its old credentials ended first" do
      token = create_mcp_token(@user)

      output = run_task("EMAIL" => "unheld@example.com", "PASSWORD" => "new-password-2")

      assert @user.reload.global_admin?
      assert @user.valid_password?("new-password-2")
      assert_not @user.valid_password?("old-password-1")
      assert token.reload.revoked?
      assert_equal [ [ true, "admin_task" ] ], GlobalAdminChange.where(user_id: @user.id).pluck(:global_admin, :source)
      assert_includes output, "its password was replaced"
    end
  end

  context "an account whose only membership is forgotten after the lookup" do
    setup do
      @user = create(:user, email: "held@example.com", password: "old-password-1", password_confirmation: "old-password-1")
      member(@user)
    end

    should "be refused without a password" do
      forgotten_once_locked(@user) do
        assert_raises(SystemExit) { run_task("EMAIL" => "held@example.com", "PASSWORD" => nil) }
      end

      assert_not @user.reload.global_admin?
      assert @user.valid_password?("old-password-1")
    end

    should "have its credentials replaced when given a password" do
      token = create_mcp_token(@user)

      forgotten_once_locked(@user) { run_task("EMAIL" => "held@example.com", "PASSWORD" => "new-password-2") }

      assert @user.reload.global_admin?
      assert_not @user.valid_password?("old-password-1")
      assert token.reload.revoked?
    end
  end

  should "create a fresh admin, not promote an account whose address was cleared after the lookup" do
    cleared = member(create(:user, email: "held@example.com", password: "old-password-1", password_confirmation: "old-password-1"))

    output = cleared_once_locked(cleared) { run_task("EMAIL" => "held@example.com", "PASSWORD" => "new-password-2") }

    admin = User.find_by!(email: "held@example.com")
    assert_not_equal cleared.id, admin.id
    assert admin.global_admin?
    assert_not cleared.reload.global_admin?
    assert cleared.valid_password?("old-password-1")
    assert_includes output, "Created global admin held@example.com."
  end

  should "refuse to create a user without a password" do
    assert_raises(SystemExit) { run_task("EMAIL" => "new-admin@example.com", "PASSWORD" => nil) }

    assert_not User.exists?(email: "new-admin@example.com")
  end
end
