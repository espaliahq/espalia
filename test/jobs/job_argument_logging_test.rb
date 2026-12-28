# frozen_string_literal: true

require "test_helper"

class JobArgumentLoggingTest < ActiveSupport::TestCase
  class EchoJob < ApplicationJob
    def perform(_text) = nil
  end

  def logged
    io = StringIO.new
    previous = ActiveJob::Base.logger
    ActiveJob::Base.logger = ActiveSupport::Logger.new(io)
    yield
    io.string
  ensure
    ActiveJob::Base.logger = previous
  end

  should "log a job's class but none of its arguments, when enqueued or performed" do
    log = logged do
      EchoJob.perform_later("Ada Quill's review")
      EchoJob.perform_now("Ada Quill's review")
    end

    assert_includes log, "EchoJob"
    assert_not_includes log, "Ada Quill"
  end

  should "leave no job class logging its arguments, ours or a gem's" do
    Rails.autoloaders.main.eager_load_dir(Rails.root.join("app/jobs"))
    jobs = [ ActiveJob::Base, ActionMailer::MailDeliveryJob, Turbo::Streams::BroadcastJob, SolidQueue::RecurringJob,
             Noticed::EventJob, *ActiveJob::Base.descendants ]

    assert_empty jobs.select(&:log_arguments?).map(&:name)
  end
end
