# frozen_string_literal: true

require "test_helper"
require_relative "../../support/slack_fixture"

class Slack::IdentityTest < ActiveSupport::TestCase
  include SlackFixture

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

  should "be unconnected for an unknown workspace" do
    identity = Slack::Identity.resolve(team_id: "T_NOPE", slack_user_id: "U_JORDAN", client: SlackFixture::FakeClient.new)
    assert_not identity.connected?
  end
end
