# frozen_string_literal: true

require "test_helper"
require_relative "../../support/rebuild_lock"

class Frameworks::PublishVersionJobTest < ActiveJob::TestCase
  include RebuildLock

  setup do
    @tenant = create(:tenant)
    @user = create(:user)
    ActsAsTenant.with_tenant(@tenant) do
      @person = create(:person, tenant: @tenant)
      @tenant_user = create(:tenant_user, tenant: @tenant, user: @user, person: @person, role: :admin)

      @framework_id = SecureRandom.uuid_v7
      handler = Frameworks::CommandHandler.new
      handler.create_framework(@framework_id, "Eng")
      handler.publish_version(@framework_id, "seed")   # v1
      handler.start_draft(@framework_id, 2, "seed")    # draft v2
    end
  end

  def framework
    ActsAsTenant.with_tenant(@tenant) { FrameworkState::Framework.find_by!(framework_id: @framework_id) }
  end

  def request_publication(**attrs)
    ActsAsTenant.with_tenant(@tenant) do
      create(:framework_publication, tenant: @tenant, framework_id: @framework_id,
        draft_version: 2, requested_by: @tenant_user, **attrs)
    end
  end

  # Runs the job, doing the given change inside the publish, after the job has
  # loaded the requester.
  def publish_after(&change)
    publication = request_publication
    handler = Frameworks::CommandHandler.new
    change_then_publish = Object.new
    change_then_publish.define_singleton_method(:publish_version) do |*args|
      change.call
      handler.publish_version(*args)
    end

    Frameworks::CommandHandler.stub(:new, change_then_publish) { Frameworks::PublishVersionJob.perform_now(publication) }
    publication
  end

  def latest_notification
    Noticed::Notification.where(recipient: @user).order(:created_at).last
  end

  context "a queued request" do
    should "publish the draft, record the outcome and notify the requester" do
      publication = request_publication

      Frameworks::PublishVersionJob.perform_now(publication)

      publication.reload
      assert publication.succeeded?
      assert_equal 2, publication.published_version
      assert_not_nil publication.finished_at
      assert_equal 2, framework.current_published_version
      assert_not framework.draft_in_progress
      assert_equal "Eng v2 is live", latest_notification.inbox_title
      assert_not FrameworkPublication.in_flight_for?(@framework_id)
    end

    should "try again while the framework rebuilds, never failing or notifying, then publish once" do
      publication = request_publication

      while_rebuilding_stream(EventStreamNaming.framework_stream(@framework_id, tenant: @tenant)) do
        assert_enqueued_with(job: Frameworks::PublishVersionJob) { Frameworks::PublishVersionJob.perform_now(publication) }
        assert_enqueued_jobs(1, only: Frameworks::PublishVersionJob) { perform_enqueued_jobs }
      end

      publication.reload
      assert publication.running?
      assert_nil publication.finished_at
      assert_nil latest_notification
      assert_not FrameworkPublication.stale.exists?(id: publication.id)

      perform_enqueued_jobs
      assert publication.reload.succeeded?
      assert_equal 2, publication.published_version
      assert_equal 1, Noticed::Notification.where(recipient: @user).count
      assert_no_enqueued_jobs only: Frameworks::PublishVersionJob
    end

    should "fail with nothing published, and notify, once an hour of rebuilds runs out" do
      job = Frameworks::PublishVersionJob.new
      publication = request_publication(status: :running, job_id: job.job_id, started_at: Time.current)
      job.arguments = [ publication ]
      job.executions = Frameworks::PublishVersionJob::RETRY_ATTEMPTS - 1

      while_rebuilding_stream(EventStreamNaming.framework_stream(@framework_id, tenant: @tenant)) do
        assert_no_enqueued_jobs(only: Frameworks::PublishVersionJob) { job.perform_now }
      end

      publication.reload
      assert publication.failed?
      assert_not_nil publication.finished_at
      assert_match(/nothing was published/, publication.error_message)
      assert framework.draft_in_progress
      assert_not FrameworkPublication.in_flight_for?(@framework_id)
      assert_equal "Publishing Eng v2 failed", latest_notification.inbox_title
    end

    ApplicationJob::ENQUEUE_ERRORS.each do |error|
      should "fail with nothing published, report the error and notify, when the queue raises #{error} for its retry" do
        publication = request_publication
        refuse = ->(*) { raise error, "the queue is down" }

        reported = capture_error_reports(error) do
          Frameworks::PublishVersionJob.queue_adapter.stub(:enqueue_at, refuse) do
            while_rebuilding_stream(EventStreamNaming.framework_stream(@framework_id, tenant: @tenant)) do
              Frameworks::PublishVersionJob.perform_now(publication)
            end
          end
        end

        publication.reload
        assert publication.failed?
        assert_not_nil publication.finished_at
        assert_match(/retry could not be queued, so nothing was published/, publication.error_message)
        assert_not FrameworkPublication.in_flight_for?(@framework_id)
        assert_equal "Publishing Eng v2 failed", latest_notification.inbox_title
        assert_equal [ "the queue is down" ], reported.map(&:error).map(&:message)
      end
    end

    should "leave a running publish alone when its first run is delivered again" do
      job = Frameworks::PublishVersionJob.new
      publication = request_publication(status: :running, job_id: job.job_id, started_at: Time.current)
      job.arguments = [ publication ]

      job.perform_now

      assert publication.reload.running?
      assert framework.draft_in_progress
      assert_nil latest_notification
    end

    should "record a domain refusal as failed and tell the requester why" do
      ActsAsTenant.with_tenant(@tenant) do
        # Retire a pre-draft capability without a mapping: the publish gate (ADR-17) refuses.
        handler = Frameworks::CommandHandler.new
        handler.publish_version(@framework_id, "seed") # close the empty draft (v2)
        cat_id = SecureRandom.uuid_v7
        cap_id = SecureRandom.uuid_v7
        handler.start_draft(@framework_id, 3, "seed")
        handler.add_capability_category(@framework_id, cat_id, "Thinking")
        handler.add_capability(@framework_id, cap_id, SecureRandom.uuid_v7, cat_id, "Legacy")
        handler.publish_version(@framework_id, "seed") # v3 with the capability
        handler.archive_capability(@framework_id, cap_id, reason: "x") # auto-opens v4, unmapped
      end
      publication = request_publication(draft_version: 4)

      Frameworks::PublishVersionJob.perform_now(publication)

      publication.reload
      assert publication.failed?
      assert_not_nil publication.finished_at
      assert_match(/mapping/i, publication.error_message)
      assert framework.draft_in_progress, "nothing was published"
      assert_equal "Publishing Eng v4 failed", latest_notification.inbox_title
      assert_match(/mapping/i, latest_notification.inbox_body)
    end

    should "refuse, in plain words, a requester who has lost publish rights" do
      ActsAsTenant.with_tenant(@tenant) { @tenant_user.update!(role: :member) }
      publication = request_publication

      Frameworks::PublishVersionJob.perform_now(publication)

      publication.reload
      assert publication.failed?
      assert_equal "You no longer have permission to publish this framework.", publication.error_message
      assert framework.draft_in_progress
      assert_match(/no longer have permission/, latest_notification.inbox_body)
    end

    should "close the request, notify and re-raise on an unexpected error" do
      publication = request_publication
      Frameworks::CommandHandler.stub(:new, ->(*) { raise ActiveRecord::StatementInvalid, "PG::QueryCanceled" }) do
        assert_raises(ActiveRecord::StatementInvalid) { Frameworks::PublishVersionJob.perform_now(publication) }
      end

      publication.reload
      assert publication.failed?
      assert_not_nil publication.finished_at, "the lock must be released"
      assert_match(/has been logged/, publication.error_message)
      assert_not FrameworkPublication.in_flight_for?(@framework_id)
      assert_equal "Publishing Eng v2 failed", latest_notification.inbox_title
    end
  end

  context "a request whose framework row is gone" do
    should "still close the request rather than leave it running" do
      publication = request_publication
      ActsAsTenant.with_tenant(@tenant) { FrameworkState::Framework.where(framework_id: @framework_id).delete_all }

      assert_raises(ActiveRecord::RecordNotFound) { Frameworks::PublishVersionJob.perform_now(publication) }

      publication.reload
      assert publication.failed?
      assert_not_nil publication.finished_at
      assert_equal "Publishing Framework v2 failed", latest_notification.inbox_title
    end
  end

  context "a requester who has left" do
    should "publish nothing and not notify them" do
      publication = request_publication
      @person.update!(status: "inactive")

      Frameworks::PublishVersionJob.perform_now(publication)

      assert publication.reload.failed?
      assert_match "no longer have permission", publication.error_message
      assert_equal 1, framework.current_published_version
      assert_nil latest_notification
    end

    should "not notify them when they leave while it publishes" do
      person_id = @person.id
      publication = publish_after { Person.unscoped.where(id: person_id).update_all(status: "inactive") }

      assert publication.reload.succeeded?
      assert_nil latest_notification
    end

    should "not notify them when their account is linked to someone who has left while it publishes" do
      left = ActsAsTenant.with_tenant(@tenant) { create(:person, tenant: @tenant, status: "inactive") }
      tenant_user_id = @tenant_user.id
      publication = publish_after { TenantUser.unscoped.where(id: tenant_user_id).update_all(person_id: left.id) }

      assert publication.reload.succeeded?
      assert_nil latest_notification
    end

    should "notify them as any member without a person when their account is unlinked while it publishes" do
      tenant_user_id = @tenant_user.id
      publication = publish_after { TenantUser.unscoped.where(id: tenant_user_id).update_all(person_id: nil) }

      assert publication.reload.succeeded?
      assert_not_nil latest_notification
    end
  end

  context "a requester with no person, tied to someone" do
    setup do
      ActsAsTenant.with_tenant(@tenant) do
        @tied = create(:person, tenant: @tenant)
        @tenant_user.update_columns(person_id: nil, tied_person_id: @tied.id)
      end
    end

    should "publish nothing when the tied person leaves before it runs" do
      publication = request_publication
      Person.unscoped.where(id: @tied.id).update_all(status: "inactive")

      Frameworks::PublishVersionJob.perform_now(publication)

      assert publication.reload.failed?
      assert_match "no longer have permission", publication.error_message
      assert_equal 1, framework.current_published_version
    end

    should "publish while the tied person is still here, and notify them" do
      publication = request_publication

      Frameworks::PublishVersionJob.perform_now(publication)

      assert publication.reload.succeeded?
      assert_not_nil latest_notification
    end

    should "not notify them of a refused publish" do
      publication = request_publication
      Person.unscoped.where(id: @tied.id).update_all(status: "inactive")

      Frameworks::PublishVersionJob.perform_now(publication)

      assert publication.reload.failed?
      assert_nil latest_notification
    end

    should "not notify them when the tied person leaves while it publishes" do
      tied_id = @tied.id
      publication = publish_after { Person.unscoped.where(id: tied_id).update_all(status: "inactive") }

      assert publication.reload.succeeded?
      assert_nil latest_notification
    end
  end

  context "a request that is no longer queued" do
    should "do nothing" do
      publication = request_publication(status: :running)

      Frameworks::PublishVersionJob.perform_now(publication)

      assert publication.reload.running?
      assert framework.draft_in_progress
      assert_nil latest_notification
    end
  end
end
