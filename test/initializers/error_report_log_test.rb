# frozen_string_literal: true

require "test_helper"

class ErrorReportLogTest < ActiveSupport::TestCase
  TENANT_ID = "019b2f3e-7c1a-7d4e-9a10-3c5e8f2b6d01"
  PERSON_ID = "019b2f3e-7c1a-7d4e-9a10-3c5e8f2b6d02"

  class ReportingJob < ApplicationJob
    def perform(_email) = nil
  end

  class ReportingController < ActionController::Base; end

  def logged
    log = StringIO.new
    original = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log)
    yield
    log.string
  ensure
    Rails.logger = original
  end

  def report(error = RuntimeError.new("boom"), **context)
    raise error
  rescue error.class => raised
    Rails.error.report(raised, context:)
  end

  should "write one line with the error's class, where it was raised and the ids it was reported with" do
    line = __LINE__ + 2
    log = logged do
      {}.fetch(:missing)
    rescue KeyError => e
      Rails.error.report(e, context: { tenant_id: TENANT_ID, person_id: PERSON_ID, publication_id: 42 })
    end

    assert_equal 1, log.lines.size
    assert_includes log, "KeyError"
    assert_includes log, "test/initializers/error_report_log_test.rb:#{line}"
    assert_includes log, "tenant_id=#{TENANT_ID}"
    assert_includes log, "person_id=#{PERSON_ID}"
    assert_includes log, "publication_id=42"
  end

  should "write a reported error that was never raised, at the line that reported it" do
    line = __LINE__ + 1
    log = logged { Rails.error.report(ArgumentError.new("boom"), context: { tenant_id: TENANT_ID }) }

    assert_includes log, "ArgumentError"
    assert_includes log, "test/initializers/error_report_log_test.rb:#{line}"
  end

  should "never write the message, which can carry a name or an email, nor its cause's" do
    log = logged do
      report(tenant_id: TENANT_ID)
    rescue StandardError
      nil
    end
    log += logged do
      begin
        raise ArgumentError, "Ada Quill, ada.quill@example.com, earns 91234.56"
      rescue ArgumentError
        raise RuntimeError, "could not rate Ada Quill: shipped the evidence text"
      end
    rescue RuntimeError => e
      Rails.error.report(e)
    end

    assert_equal 2, log.lines.size
    assert_not_includes log, "boom"
    assert_not_includes log, "Ada Quill"
    assert_not_includes log, "ada.quill@example.com"
    assert_not_includes log, "91234.56"
    assert_not_includes log, "evidence text"
  end

  should "never write params, records or their attributes, nor anything else that is not an id" do
    person = build(:person, name: "Ada Quill", email: "ada.quill@example.com")
    log = logged do
      report(params: { "email" => "ada.quill@example.com", "note" => "Ada Quill" },
             person:, attributes: person.attributes, name: "Ada Quill",
             person_id: "ada.quill@example.com", tenant_id: TENANT_ID,
             job: ReportingJob.new("ada.quill@example.com"))
    end

    assert_includes log, "tenant_id=#{TENANT_ID}"
    assert_includes log, "job=ErrorReportLogTest::ReportingJob"
    assert_not_includes log, "Ada Quill"
    assert_not_includes log, "ada.quill@example.com"
    assert_not_includes log, "params"
    assert_not_includes log, "attributes"
  end

  should "write the controller as its class name only, never the instance, its action or its params" do
    controller = ReportingController.new
    controller.params = { "email" => "ada.quill@example.com", "name" => "Ada Quill" }
    controller.action_name = "update"
    log = logged { report(controller:, tenant_id: TENANT_ID) }

    assert_includes log, "controller=ErrorReportLogTest::ReportingController"
    assert_not_includes log, "#<"
    assert_not_includes log, "update"
    assert_not_includes log, "Ada Quill"
    assert_not_includes log, "ada.quill@example.com"
  end
end
