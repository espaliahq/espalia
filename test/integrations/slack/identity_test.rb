# frozen_string_literal: true

require "test_helper"
require_relative "../../support/slack_fixture"

class Slack::IdentityTest < ActiveSupport::TestCase
  include SlackFixture

  class CountingClient < SlackFixture::FakeClient
    attr_reader :email_lookups, :emails

    def initialize(...)
      super
      @email_lookups = 0
    end

    def user_email(slack_user_id) = (@email_lookups += 1; super)
  end

  setup { build_slack_fixture }

  should "resolve a member by the cached Slack id without asking Slack" do
    fake = SlackFixture::FakeClient.new(emails: {})
    identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_JORDAN", client: fake)
    assert identity.member?
    assert_equal @giver.id, identity.person.id
    assert_equal @giver_user.id, identity.authorization_context.user.id
  end

  should "resolve a member by email and cache the Slack id" do
    ActsAsTenant.with_tenant(@tenant) { @giver_tu.update_column(:slack_user_id, nil) }
    fake = SlackFixture::FakeClient.new(emails: { "U_NEW" => "JORDAN@example.com" })
    identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_NEW", client: fake)
    assert identity.member?
    assert_equal "U_NEW", @giver_tu.reload.slack_user_id
  end

  context "once the person has left" do
    setup { ActsAsTenant.with_tenant(@tenant) { @giver.update_column(:status, "inactive") } }

    should "act as no one by the cached Slack id" do
      identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_JORDAN", client: SlackFixture::FakeClient.new(emails: { "U_JORDAN" => "jordan@example.com" }))

      assert_not identity.member?
      assert_not identity.can_give?
    end

    should "act as no one by email" do
      ActsAsTenant.with_tenant(@tenant) { @giver_tu.update_column(:slack_user_id, nil) }
      identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_NEW", client: SlackFixture::FakeClient.new(emails: { "U_NEW" => "jordan@example.com" }))

      assert_not identity.member?
      assert_not identity.can_give?
      assert_nil @giver_tu.reload.slack_user_id
    end
  end

  should "act as no one for a Person without an account who has left" do
    ActsAsTenant.with_tenant(@tenant) { @newcomer.update_column(:status, "inactive") }
    identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_NIA", client: SlackFixture::FakeClient.new(emails: { "U_NIA" => "newcomer@example.com" }))

    assert_not identity.person_only?
    assert_not identity.can_give?
  end

  should "never match a membership on a blank Slack id" do
    create(:tenant_user, tenant: @tenant, user: create(:user), role: :member, slack_user_id: nil) # a member with no cached id
    with_fake_slack do
      identity = Slack::Identity.resolve(team_id: SlackFixture::TEAM_ID, slack_user_id: nil)
      assert_not identity.connected?
      assert_not identity.member?
    end
  end

  should "tell a Person without an account apart from a stranger" do
    fake = SlackFixture::FakeClient.new(emails: { "U_NIA" => "newcomer@example.com", "U_GHOST" => "ghost@example.com" })
    nia = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_NIA", client: fake)
    assert nia.person_only?
    assert_not nia.member?
    assert_equal "newcomer@example.com", nia.email

    ghost = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_GHOST", client: fake)
    assert ghost.connected?
    assert_not ghost.member?
    assert_not ghost.person_only?
  end

  should "act as no one when the member's person is held by another account" do
    ActsAsTenant.with_tenant(@tenant) do
      user = create(:user, email: "shared@example.com")
      create(:tenant_user, tenant: @tenant, user:, person: nil, role: :member, slack_user_id: "U_SHARED")
      held = create(:person, tenant: @tenant, email: "shared@example.com")
      create(:tenant_user, tenant: @tenant, person: nil).link_to!(held, match: :admin)
    end

    identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_SHARED", client: SlackFixture::FakeClient.new)

    assert identity.connected?
    assert_not identity.member?
  end

  should "act as no one, and link nothing, when the member's address names a person who has left" do
    membership = ActsAsTenant.with_tenant(@tenant) do
      create(:person, tenant: @tenant, email: "gone@example.com", status: "inactive")
      create(:tenant_user, tenant: @tenant, user: create(:user, email: "gone@example.com"), person: nil, role: :member,
                           slack_user_id: "U_GONE")
    end

    identity = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id: "U_GONE", client: SlackFixture::FakeClient.new)

    assert identity.connected?
    assert_not identity.member?
    assert_nil identity.person
    assert_nil membership.reload.person_id
  end

  context "a Slack user who resolves to no one" do
    setup do
      @cache = ActiveSupport::Cache::MemoryStore.new
      travel(Slack::Identity::MISS_MARGIN + 1.second) # past the fixture rows written in setup
    end

    should "be remembered, so their next event makes no users.info call" do
      fake = CountingClient.new(emails: { "U_GHOST" => "ghost@example.com" })

      with_cache do
        2.times { assert_not resolve("U_GHOST", fake).can_give? }
      end

      assert_equal 1, fake.email_lookups
    end

    should "be remembered when Slack holds no email for them" do
      fake = CountingClient.new(emails: {})

      with_cache { 2.times { assert_not resolve("U_BLANK", fake).can_give? } }

      assert_equal 1, fake.email_lookups
    end

    should "hold only the time of the miss, never their address" do
      freeze_time do
        with_cache { resolve("U_GHOST", CountingClient.new(emails: { "U_GHOST" => "ghost@example.com" })) }

        assert_equal Time.current - Slack::Identity::MISS_MARGIN, @cache.read(miss_key("U_GHOST"))
        assert_not_includes miss_key("U_GHOST"), "U_GHOST"
      end
    end

    should "resolve to a person whose row is dated just before the miss" do
      fake = CountingClient.new(emails: { "U_GHOST" => "ghost@example.com" })

      with_cache do
        resolve("U_GHOST", fake)
        # committed after the lookup, but stamped before it began
        ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "ghost@example.com", updated_at: 30.seconds.ago) }

        assert resolve("U_GHOST", fake).person_only?
      end
    end

    should "be forgotten once the window has passed" do
      fake = CountingClient.new(emails: { "U_GHOST" => "ghost@example.com" })

      with_cache do
        resolve("U_GHOST", fake)
        travel(Slack::Identity::MISS_WINDOW + 1.second) do
          assert_nil @cache.read(miss_key("U_GHOST"))
          resolve("U_GHOST", fake)
        end
      end

      assert_equal 2, fake.email_lookups
    end

    should "ask Slack again once the workspace is reconnected" do
      fake = CountingClient.new(emails: {})

      with_cache do
        resolve("U_SCOPED", fake)
        travel(1.minute) { @tenant.connect_slack!(bot_token: "xoxb-test", team_id: TEAM_ID, team_name: "Acme") } # a reinstall: nothing changes
        fake.emails["U_SCOPED"] = "jordan@example.com"

        travel(2.minutes) { assert resolve("U_SCOPED", fake).member? }
      end

      assert_equal 2, fake.email_lookups
    end

    should "resolve to a member who joins with their address, with no wait" do
      fake = CountingClient.new(emails: { "U_GHOST" => "ghost@example.com" })

      with_cache do
        resolve("U_GHOST", fake)
        ActsAsTenant.with_tenant(@tenant) do
          create(:tenant_user, tenant: @tenant, user: create(:user, email: "ghost@example.com"),
                               person: create(:person, tenant: @tenant, email: "ghost@example.com"), role: :member)
        end

        assert resolve("U_GHOST", fake).member?
      end

      assert_equal 2, fake.email_lookups
    end

    should "ask Slack again once a leaver's row changes, as it may have held a membership back" do
      fake = CountingClient.new(emails: { "U_GONE" => "gone@example.com" })
      leaver = ActsAsTenant.with_tenant(@tenant) do
        create(:person, tenant: @tenant, email: "gone@example.com", status: "inactive", updated_at: 1.hour.ago)
      end

      with_cache do
        resolve("U_GONE", fake)
        travel(1.second) { ActsAsTenant.with_tenant(@tenant) { leaver.update!(email: "moved-on@example.com") } }
        travel(2.seconds) { resolve("U_GONE", fake) }
      end

      assert_equal 2, fake.email_lookups
    end

    should "resolve to a person added with their address, with no wait" do
      fake = CountingClient.new(emails: { "U_GHOST" => "ghost@example.com" })

      with_cache do
        resolve("U_GHOST", fake)
        ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "Ghost@example.com") }

        assert resolve("U_GHOST", fake).person_only?
      end
    end

    should "match a joiner on Slack's current address, not the remembered one" do
      fake = CountingClient.new(emails: { "U_GHOST" => "ghost@example.com" })

      with_cache do
        resolve("U_GHOST", fake)
        fake.emails["U_GHOST"] = "renamed@example.com"
        ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, email: "ghost@example.com") }

        assert_not resolve("U_GHOST", fake).can_give?
      end
    end
  end

  should "remember no miss for a person without an account" do
    travel(Slack::Identity::MISS_MARGIN + 1.second)
    fake = CountingClient.new(emails: { "U_NIA" => "newcomer@example.com" })

    with_cache { 2.times { assert resolve("U_NIA", fake).person_only? } }

    assert_equal 2, fake.email_lookups
  end

  should "be unconnected for an unknown workspace" do
    identity = Slack::Identity.resolve(team_id: "T_NOPE", slack_user_id: "U_JORDAN", client: SlackFixture::FakeClient.new)
    assert_not identity.connected?
  end

  private

  def resolve(slack_user_id, client) = Slack::Identity.resolve(team_id: TEAM_ID, slack_user_id:, client:)

  def miss_key(slack_user_id) = Slack::Identity.send(:miss_key, @tenant, TEAM_ID, slack_user_id)

  def with_cache(&) = Rails.stub(:cache, @cache ||= ActiveSupport::Cache::MemoryStore.new, &)
end
