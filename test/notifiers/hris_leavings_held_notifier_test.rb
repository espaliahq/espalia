# frozen_string_literal: true

require "test_helper"

class HrisLeavingsHeldNotifierTest < ActiveSupport::TestCase
  include ActiveJob::TestHelper

  setup do
    @tenant = create(:tenant, name: "Acme Robotics")
    @admin = create(:user)
    @second_admin = create(:user)
    @member = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      create(:tenant_user, tenant: @tenant, user: @admin, role: :admin, person: create(:person, tenant: @tenant, name: "Ada Admin"))
      @second = create(:tenant_user, tenant: @tenant, user: @second_admin, role: :admin,
                                     person: create(:person, tenant: @tenant, name: "Bo Admin"))
      create(:tenant_user, tenant: @tenant, user: @member, role: :member)
    end
    ActsAsTenant.current_tenant = @tenant
  end

  def record_held(today: Date.new(2026, 12, 1), **marks)
    HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 7, missing: 4, inactive: 3, employed: 40,
                                       people_digest: "e" * 64, today:, **marks)
  end

  def routes = Rails.application.routes.url_helpers

  def deliver_slack = Slack::Client.stub(:new, @slack) { 2.times { perform_enqueued_jobs } }

  def notices_for(user) = user.notifications.reload.where(type: "HrisLeavingsHeldNotifier::Notification").to_a

  should "tell each admitted admin once when a hold starts, by counts alone" do
    record_held

    assert_equal 1, notices_for(@admin).size
    assert_equal 1, notices_for(@second_admin).size
    assert_empty notices_for(@member)

    notice = notices_for(@admin).first
    assert_equal "The HRIS sync held back leavers", notice.inbox_title
    assert_equal "7 of 40 employed people would have left at once (4 missing from HiBob, 3 marked inactive), more than " \
                 "the sync lets go in one run. An admin can let these leavings through once from the HRIS page.", notice.inbox_body
    assert_no_match(/Ada|Bo Admin|#{"e" * 64}/, notice.event.params.to_json)
  end

  context "with an admin of another tenant" do
    setup do
      @outsider = create(:user)
      @other = create(:tenant)
      ActsAsTenant.with_tenant(@other) { create(:tenant_user, tenant: @other, user: @outsider, role: :admin) }
      @issue = record_held
      [ @admin, @second_admin, @outsider ].each { it.notifications.delete_all }
    end

    should "never tell them when the hold is recorded" do
      ActsAsTenant.with_tenant(@tenant) { HrisSyncIssue.clear_leavings_held }
      record_held

      assert_empty notices_for(@outsider)
    end

    should "reach only the issue's tenant's admins with no current tenant" do
      ActsAsTenant.without_tenant { HrisLeavingsHeldNotifier.notify(@issue) }

      assert_equal [ 1, 1, 0 ], [ @admin, @second_admin, @outsider ].map { notices_for(it).size }
    end

    should "reach only the issue's tenant's admins with another tenant current" do
      ActsAsTenant.with_tenant(@other) { HrisLeavingsHeldNotifier.notify(@issue) }

      assert_equal [ 1, 1, 0 ], [ @admin, @second_admin, @outsider ].map { notices_for(it).size }
      assert_equal @tenant.id, notices_for(@admin).first.event.params[:tenant_id]
    end
  end

  should "tell no one again while the same hold stands" do
    record_held
    record_held(today: Date.new(2026, 12, 2))

    assert_equal 1, notices_for(@admin).size
  end

  should "tell admins again when a cleared hold starts afresh" do
    record_held
    HrisSyncIssue.clear_leavings_held
    record_held(today: Date.new(2026, 12, 5))

    assert_equal 2, notices_for(@admin).size
  end

  should "leave out an admin who is no longer admitted" do
    @second.person.update!(status: "inactive")

    record_held

    assert_equal 1, notices_for(@admin).size
    assert_empty notices_for(@second_admin)
  end

  should "say to check the connection when the response held nobody" do
    HrisSyncIssue.record_leavings_held(provider: "hibob", would_leave: 40, missing: 40, inactive: 0, employed: 40, returned_nobody: true)

    assert_equal "HiBob returned none of the 40 employed people. Check the HRIS connection; leavings from an empty response " \
                 "can't be let through.", notices_for(@admin).first.inbox_body
  end

  should "link to the HRIS page only inside the organisation that held the sync" do
    record_held
    notice = notices_for(@admin).first

    assert_equal routes.tenant_integration_path("hris"), notice.inbox_url

    ActsAsTenant.with_tenant(create(:tenant)) do
      assert_equal routes.notifications_path, notice.inbox_url
      assert_match "Switch to Acme Robotics to see it.", notice.inbox_body
    end
  end

  should "read the name and the reader's admission in one query" do
    record_held
    notice = notices_for(@admin).first
    notice.event
    notice.recipient

    ActsAsTenant.with_tenant(create(:tenant)) do
      ActiveRecord::Base.uncached { assert_queries_count(1) { assert_match "Switch to Acme Robotics", notice.inbox_body } }
    end
  end

  should "give no switch hint, and so no name, to a reader the organisation no longer admits" do
    record_held
    notice = notices_for(@admin).first
    TenantUser.find_by!(user: @admin).destroy!
    @tenant.update!(name: "Acme Labs")

    ActsAsTenant.with_tenant(create(:tenant)) do
      assert_no_match "Switch to", notice.inbox_body
      assert_no_match "Acme", notice.inbox_body
    end
  end

  should "name the organisation in the Slack message, with no switch hint, wherever it is read" do
    record_held
    notice = notices_for(@admin).first
    body = "7 of 40 employed people would have left at once (4 missing from HiBob, 3 marked inactive), more than " \
           "the sync lets go in one run. An admin can let these leavings through once from the HRIS page."

    [ @tenant, create(:tenant), nil ].each do |current|
      ActsAsTenant.with_tenant(current) do
        assert_equal [ "The HRIS sync held back leavers in Acme Robotics", body ], [ notice.slack_title, notice.slack_body ]
      end
    end
    assert_equal "The HRIS sync held back leavers", notice.inbox_title
  end

  should "give the Slack message no link, inside the held organisation or out of it" do
    record_held
    notice = notices_for(@admin).first

    assert_nil notice.slack_url
    ActsAsTenant.with_tenant(create(:tenant)) { assert_nil notice.slack_url }
  end

  context "over Slack" do
    setup do
      @slack = Class.new do
        attr_reader :posted

        def initialize = @posted = []
        def lookup_user_id_by_email(_email) = "U123"

        def post_dm(**kwargs)
          @posted << kwargs
          { "ok" => true }
        end
      end.new
      @tenant.connect_slack!(bot_token: "xoxb-1", team_id: "T1", team_name: "Acme")
      @admin.update_notification_preference(:hris_leavings_held, in_app: false, slack: true)
      @second_admin.update_notification_preference(:hris_leavings_held, in_app: false, slack: false)
    end

    should "send the Slack message to a reader still an admin when it goes out" do
      record_held
      deliver_slack

      assert_match "The HRIS sync held back leavers in Acme Robotics", @slack.posted.sole[:blocks].first.dig(:text, :text)
    end

    should "send no Slack message to a reader demoted before it goes out" do
      record_held
      TenantUser.find_by!(user: @admin).update!(role: :member)
      deliver_slack

      assert_performed_jobs 2, only: SlackDeliveryMethod
      assert_empty @slack.posted
    end

    should "send no Slack message once the hold it told of has cleared" do
      record_held
      HrisSyncIssue.where(kind: "leavings_held").delete_all
      deliver_slack

      assert_performed_jobs 2, only: SlackDeliveryMethod
      assert_empty @slack.posted
    end
  end

  should "report a failed delivery and still record the hold" do
    failure = RuntimeError.new("inbox down")
    HrisLeavingsHeldNotifier.stub(:with, ->(*) { raise failure }) do
      assert_error_reported(failure) { assert record_held }
    end

    assert HrisSyncIssue.leavings_held
  end
end
