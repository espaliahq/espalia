# frozen_string_literal: true

require "test_helper"

class SeedAdminTest < ActiveSupport::TestCase
  include AccountMembershipHelpers

  DEV = ActiveSupport::StringInquirer.new("development")
  PROD = ActiveSupport::StringInquirer.new("production")

  def with_env(vars)
    old = vars.keys.index_with { |key| ENV[key] }
    vars.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    yield
  ensure
    old.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  def bootstrap(env:, **vars)
    output = StringIO.new
    user = with_env({ "SEED_ADMIN_EMAIL" => nil, "SEED_ADMIN_PASSWORD" => nil }.merge(vars)) do
      SeedAdmin.bootstrap!(env: env, output: output)
    end
    [ user, output.string ]
  end

  should "create the fixed dev admin outside production and say how to sign in" do
    user, output = bootstrap(env: DEV)

    assert user.global_admin?
    assert_equal SeedAdmin::DEV_EMAIL, user.email
    assert_includes output, "Sign in with admin@example.com / password123"
  end

  should "create from SEED_ADMIN_* in production without printing the password" do
    user, output = bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => "ops@example.org", "SEED_ADMIN_PASSWORD" => "s3eded-secret")

    assert user.global_admin?
    assert_equal "ops@example.org", user.email
    assert_includes output, "the SEED_ADMIN_PASSWORD you set"
    assert_not_includes output, "s3eded-secret"
  end

  should "be a no-op once the admin exists" do
    existing, = bootstrap(env: DEV)

    user, output = bootstrap(env: DEV)

    assert_equal existing.id, user.id
    assert_includes output, "already exists"
  end

  should "hand back any existing global admin in production with nothing set" do
    existing = create(:user, global_admin: true)

    user, output = bootstrap(env: PROD)

    assert_equal existing.id, user.id
    assert_includes output, "already exists"
  end

  should "promote an existing plain user with the admin email" do
    member(create(:user, email: SeedAdmin::DEV_EMAIL, global_admin: false))

    user, output = bootstrap(env: DEV)

    assert user.reload.global_admin?
    assert_includes output, "Promoted"
  end

  should "refuse to promote an account no tenant holds, and leave it as it was" do
    unheld = create(:user, email: SeedAdmin::DEV_EMAIL, global_admin: false)

    error = assert_raises(ArgumentError) { bootstrap(env: DEV) }

    assert_includes error.message, "admin:create"
    assert_not unheld.reload.global_admin?
  end

  should "refuse an account whose only membership is forgotten after the lookup" do
    held = member(create(:user, email: SeedAdmin::DEV_EMAIL, global_admin: false))

    forgotten_once_locked(held) do
      assert_raises(ArgumentError) { bootstrap(env: DEV) }
    end

    assert_not held.reload.global_admin?
  end

  should "create a fresh admin, not promote an account whose address was cleared after the lookup" do
    cleared = member(create(:user, email: SeedAdmin::DEV_EMAIL, global_admin: false))

    user, output = cleared_once_locked(cleared) { bootstrap(env: DEV) }

    assert_not_equal cleared.id, user.id
    assert_equal SeedAdmin::DEV_EMAIL, user.email
    assert user.global_admin?
    assert_not cleared.reload.global_admin?
    assert_includes output, "Creating admin user"
  end

  should "stay idempotent under a mixed-case padded override" do
    first, = bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => " Ops@Example.org ", "SEED_ADMIN_PASSWORD" => "s3eded-secret")
    second, output = bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => " Ops@Example.org ", "SEED_ADMIN_PASSWORD" => "s3eded-secret")

    assert_equal first.id, second.id
    assert_includes output, "already exists"
  end

  should "never print a supplied password, even outside production" do
    _, output = bootstrap(env: DEV, "SEED_ADMIN_EMAIL" => "me@example.org", "SEED_ADMIN_PASSWORD" => "my-own-secret")

    assert_not_includes output, "my-own-secret"
    assert_includes output, "the SEED_ADMIN_PASSWORD you set"
  end

  should "not re-promote a demoted account in production while an admin exists" do
    bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => "ops@example.org", "SEED_ADMIN_PASSWORD" => "s3eded-secret")
    demoted = create(:user, email: "former@example.org", global_admin: false)

    user, = bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => "former@example.org", "SEED_ADMIN_PASSWORD" => "s3eded-secret")

    assert_equal "ops@example.org", user.email
    assert_not demoted.reload.global_admin?
  end

  should "refuse a half-set override even outside production" do
    error = assert_raises(ArgumentError) { bootstrap(env: DEV, "SEED_ADMIN_EMAIL" => "me@example.org") }
    assert_match(/SEED_ADMIN_PASSWORD/, error.message)

    error = assert_raises(ArgumentError) { bootstrap(env: DEV, "SEED_ADMIN_PASSWORD" => "my-own-secret") }
    assert_match(/SEED_ADMIN_EMAIL/, error.message)
  end

  should "never mint a second production admin from a rotated email" do
    existing, = bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => "ops@example.org", "SEED_ADMIN_PASSWORD" => "s3eded-secret")

    user, output = bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => "other@example.org", "SEED_ADMIN_PASSWORD" => "another-secret")

    assert_equal existing.id, user.id
    assert_nil User.find_by(email: "other@example.org")
    assert_includes output, "already exists"
  end

  should "still create the documented dev admin beside an existing admin" do
    create(:user, global_admin: true)

    user, = bootstrap(env: DEV)

    assert_equal SeedAdmin::DEV_EMAIL, user.email
  end

  should "refuse a first production deploy that sets nothing" do
    error = assert_raises(ArgumentError) { bootstrap(env: PROD) }

    assert_match(/SEED_ADMIN_EMAIL/, error.message)
  end

  context "the audit" do
    should "record a promotion and a new admin as seed" do
      promoted = member(create(:user, email: SeedAdmin::DEV_EMAIL))
      bootstrap(env: DEV)
      created, = bootstrap(env: DEV, "SEED_ADMIN_EMAIL" => "ops@example.org", "SEED_ADMIN_PASSWORD" => "s3eded-secret")

      assert_equal [ [ true, "seed" ] ], GlobalAdminChange.where(user_id: promoted.id).pluck(:global_admin, :source)
      assert_equal [ [ true, "seed" ] ], GlobalAdminChange.where(user_id: created.id).pluck(:global_admin, :source)
    end

    should "record nothing when production already has an admin" do
      create(:user, global_admin: true)

      assert_no_difference -> { GlobalAdminChange.count } do
        bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => "ops@example.org", "SEED_ADMIN_PASSWORD" => "s3eded-secret")
      end
    end
  end

  should "refuse an email without a password" do
    assert_raises(ArgumentError) { bootstrap(env: PROD, "SEED_ADMIN_EMAIL" => "ops@example.org") }
  end
end
