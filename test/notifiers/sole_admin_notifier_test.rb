# frozen_string_literal: true

require "test_helper"

class SoleAdminNotifierTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  class FakeSlack
    attr_reader :posted

    def initialize = @posted = []
    def lookup_user_id_by_email(_email) = "U123"

    def post_dm(**kwargs)
      @posted << kwargs
      { "ok" => true }
    end
  end

  setup do
    @tenant = create(:tenant, name: "Acme Robotics")
    @tenant.connect_slack!(bot_token: "xoxb-1", team_id: "T1", team_name: "Acme")
    @user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @user, role: :admin,
                           person: create(:person, tenant: @tenant, email: "alex@acme.com"))
      @other = create(:tenant_user, tenant: @tenant, role: :member, person: create(:person, tenant: @tenant))
    end
    @user.update_notification_preference(:sole_admin, in_app: false, slack: true)
  end

  should "send its Slack message with no button, though the job runs in the notice's organisation" do
    fake = FakeSlack.new
    Rails.application.config.action_mailer.stub(:default_url_options, { host: "espalia.example" }) do
      Slack::Client.stub(:new, fake) do
        perform_enqueued_jobs do
          ActsAsTenant.with_tenant(@tenant) do
            SoleAdminNotifier.with(tenant_id: @tenant.id).deliver(@user)
          end
        end
      end
    end

    blocks = fake.posted.sole[:blocks]
    assert_match "You're the only admin of Acme Robotics", blocks.first.dig(:text, :text)
    assert_not blocks.any? { |block| block[:type] == "actions" }
  end

  should "send no Slack message when the reader is demoted before it goes out" do
    fake = FakeSlack.new
    ActsAsTenant.with_tenant(@tenant) do
      SoleAdminNotifier.with(tenant_id: @tenant.id).deliver(@user)
      @other.update!(role: :admin)
      TenantUser.find_by!(user: @user).update!(role: :member)
    end

    Slack::Client.stub(:new, fake) { 2.times { perform_enqueued_jobs } }

    assert_performed_jobs 1, only: SlackDeliveryMethod

    assert_empty fake.posted
  end

  should "show the name the organisation has when read, not one stored with the notice" do
    @user.update_notification_preference(:sole_admin, in_app: true, slack: false)
    ActsAsTenant.with_tenant(@tenant) do
      SoleAdminNotifier.with(tenant_id: @tenant.id, tenant_name: @tenant.name).deliver(@user)
    end
    @tenant.update!(name: "Acme Labs")

    assert_equal "You're the only admin of Acme Labs", Noticed::Notification.where(recipient: @user).sole.inbox_title
  end

  should "read the name and the reader's admission in one query" do
    @user.update_notification_preference(:sole_admin, in_app: true, slack: false)
    ActsAsTenant.with_tenant(@tenant) { SoleAdminNotifier.with(tenant_id: @tenant.id).deliver(@user) }
    notice = Noticed::Notification.where(recipient: @user).sole
    notice.event
    notice.recipient

    ActiveRecord::Base.uncached { assert_queries_count(1) { notice.inbox_title } }
  end

  should "name no organisation once it is gone" do
    @user.update_notification_preference(:sole_admin, in_app: true, slack: false)
    SoleAdminNotifier.with(tenant_id: SecureRandom.uuid).deliver(@user, enqueue_job: false)

    assert_equal "You're the only admin of an organisation",
                 Noticed::Notification.where(recipient: @user).sole.inbox_title
  end

  should "not name the organisation to a reader it no longer admits, even by a name given after they left" do
    @user.update_notification_preference(:sole_admin, in_app: true, slack: false)
    ActsAsTenant.with_tenant(@tenant) { SoleAdminNotifier.with(tenant_id: @tenant.id).deliver(@user) }
    ActsAsTenant.with_tenant(@tenant) { TenantUser.find_by!(user: @user).destroy! }
    @tenant.update!(name: "Acme Labs")

    assert_equal "You're the only admin of an organisation",
                 Noticed::Notification.where(recipient: @user).sole.inbox_title
  end

  should "send no Slack message, and raise nothing, once the organisation is gone" do
    fake = FakeSlack.new
    Slack::Client.stub(:new, fake) do
      perform_enqueued_jobs do
        SoleAdminNotifier.with(tenant_id: SecureRandom.uuid).deliver(@user)
      end
    end

    assert_empty fake.posted
  end
end
