# frozen_string_literal: true

require "test_helper"

class ErrorReportLogTest < ActiveSupport::TestCase
  TENANT_ID = "019b2f3e-7c1a-7d4e-9a10-3c5e8f2b6d01"
  PERSON_ID = "019b2f3e-7c1a-7d4e-9a10-3c5e8f2b6d02"
  PUBLICATION_ID = "019b2f3e-7c1a-7d4e-9a10-3c5e8f2b6d03"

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
      Rails.error.report(e, context: { tenant_id: TENANT_ID, person_id: PERSON_ID, publication_id: PUBLICATION_ID })
    end

    assert_equal 1, log.lines.size
    assert_includes log, "KeyError"
    assert_includes log, "test/initializers/error_report_log_test.rb:#{line}"
    assert_includes log, "tenant_id=#{TENANT_ID}"
    assert_includes log, "person_id=#{PERSON_ID}"
    assert_includes log, "publication_id=#{PUBLICATION_ID}"
  end

  should "write a reported error that was never raised, at the line that reported it" do
    line = __LINE__ + 1
    log = logged { Rails.error.report(ArgumentError.new("boom"), context: { tenant_id: TENANT_ID }) }

    assert_includes log, "ArgumentError"
    assert_includes log, "test/initializers/error_report_log_test.rb:#{line}"
  end

  should "never write the message, nor its cause's, while config.x.log_error_messages is off" do
    with_log_error_messages(false) { assert_no_message_written }
  end

  def assert_no_message_written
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

  should "write the message as the last field while config.x.log_error_messages is on" do
    log = with_log_error_messages(true) { logged { report(RuntimeError.new("could not rate"), tenant_id: TENANT_ID) } }

    assert_match(/ tenant_id=#{TENANT_ID} message="could not rate"\n\z/, log)
  end

  should "write a message that spans lines, or holds other control characters, on one line" do
    error = RuntimeError.new("first\r\n[error_report] class=Forged\nthird\e[31m\u2028fourth\tfifth")
    log = with_log_error_messages(true) { logged { report(error, tenant_id: TENANT_ID) } }

    assert_equal 1, log.lines.size
    assert_match(/ message="first \[error_report\] class=Forged third \[31m fourth fifth"\n\z/, log)
  end

  should "quote the message, so text in it cannot pass for a field" do
    error = RuntimeError.new('rated "high" tenant_id=forged')
    log = with_log_error_messages(true) { logged { report(error, tenant_id: TENANT_ID) } }

    assert_match(/ tenant_id=#{TENANT_ID} message="rated \\"high\\" tenant_id=forged"\n\z/, log)
  end

  should "still write the line, without a message, for a message that is not valid UTF-8" do
    error = RuntimeError.new((+"bad \xFF bytes").force_encoding(Encoding::UTF_8))
    log = with_log_error_messages(true) { logged { report(error, tenant_id: TENANT_ID) } }

    assert_match(/\A\[error_report\] class=RuntimeError .* tenant_id=#{TENANT_ID}\n\z/, log)
    assert_not_includes log, "message="
  end

  should "write no message field for a blank message" do
    log = with_log_error_messages(true) { logged { report(RuntimeError.new(" \n "), tenant_id: TENANT_ID) } }

    assert_not_includes log, "message="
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

  should "write a job or controller only when it names a real class, never a capitalised word" do
    log = logged { report(job: "Ada", controller: "Quill", tenant_id: TENANT_ID) }

    assert_includes log, "tenant_id=#{TENANT_ID}"
    assert_not_includes log, "Ada"
    assert_not_includes log, "Quill"
  end

  should "write only internal record ids, never an HRIS employee number or a relation's query" do
    log = logged do
      report(external_id: "12345", hris_employee_ids: [ 12_345 ], person_ids: Person.where(name: "Ada Quill"),
             tenant_id: TENANT_ID)
    end

    assert_includes log, "tenant_id=#{TENANT_ID}"
    assert_not_includes log, "12345"
    assert_not_includes log, "person_ids"
  end

  should "write a handled error as a warning and an unhandled one as an error" do
    log = StringIO.new
    original = Rails.logger
    Rails.logger = ActiveSupport::Logger.new(log).tap { it.formatter = ->(level, *, message) { "#{level} #{message}\n" } }
    Rails.error.report(KeyError.new("boom"), handled: true)
    Rails.error.report(KeyError.new("boom"), handled: false)

    assert_match(/\AWARN \[error_report\] class=KeyError.*\nERROR \[error_report\] class=KeyError/m, log.string)
  ensure
    Rails.logger = original
  end

  should "write only the class names when writing the line fails" do
    log = logged { ErrorReportLog.new.report(KeyError.new("Ada Quill"), handled: true, severity: :warning, context: nil) }

    assert_equal "[error_report] could not log a KeyError: NoMethodError\n", log
  end

  context "describe" do
    should "give the class alone while config.x.log_error_messages is off" do
      with_log_error_messages(false) { assert_equal "KeyError", ErrorReportLog.describe(KeyError.new("Ada Quill")) }
    end

    should "give the class and the message on one line while it is on" do
      with_log_error_messages(true) do
        assert_equal "KeyError: key not found: :name", ErrorReportLog.describe(KeyError.new("key not found: :name"))
        assert_equal "RuntimeError: one two three", ErrorReportLog.describe(RuntimeError.new("one\ntwo\r\n\u2029three"))
      end
    end

    should "give the class alone for a blank message, or one that cannot be read" do
      unreadable = Class.new(StandardError) { def message = raise(NoMethodError) }.new
      with_log_error_messages(true) do
        assert_equal "RuntimeError", ErrorReportLog.describe(RuntimeError.new(""))
        assert_nil ErrorReportLog.message_of(unreadable)
      end
    end

    should "give a refusal's fixed line in place of its message while it is off, and its message while it is on" do
      refused = Class.new(RuntimeError) do
        include ErrorReportLog::Refusal

        const_set(:REFUSAL, "Nothing was changed")
        def self.name = "Refused"
      end.new("Ada Quill changed")

      with_log_error_messages(false) { assert_equal "Refused: Nothing was changed", ErrorReportLog.describe(refused) }
      with_log_error_messages(true) { assert_equal "Refused: Ada Quill changed", ErrorReportLog.describe(refused) }
    end

    should "keep the whole message, however long" do
      long = "x" * 10_000
      with_log_error_messages(true) { assert_equal "RuntimeError: #{long}", ErrorReportLog.describe(RuntimeError.new(long)) }
    end
  end

  context "text_of" do
    should "give a message without its error on one line while the switch is on, and nothing while it is off" do
      with_log_error_messages(true) { assert_equal "one two", ErrorReportLog.text_of("one\r\ntwo ") }
      with_log_error_messages(false) { assert_nil ErrorReportLog.text_of("one two") }
    end
  end

  context "location_of" do
    should "give the app file and line that raised an error, the first frame when none is the app's, else unknown" do
      app = RuntimeError.new.tap { it.set_backtrace([ "/gems/x/lib/x.rb:9:in 'x'", "#{Rails.root}/app/models/person.rb:4:in 'y'" ]) }
      gem = RuntimeError.new.tap { it.set_backtrace([ "/gems/x/lib/x.rb:9:in 'x'" ]) }

      assert_equal "app/models/person.rb:4", ErrorReportLog.location_of(app)
      assert_equal "/gems/x/lib/x.rb:9", ErrorReportLog.location_of(gem)
      assert_equal "unknown", ErrorReportLog.location_of(RuntimeError.new)
    end
  end

  context "capped" do
    should "cut a line that quotes client text at 300 characters" do
      assert_equal 300, ErrorReportLog.capped("x" * 10_000).length
      assert_equal "short", ErrorReportLog.capped("short")
      assert_equal "", ErrorReportLog.capped(nil)
    end
  end

  context "LOG_ERROR_MESSAGES" do
    should "turn messages on when unset or exactly true" do
      assert Espalia::Application.log_error_messages?({})
      assert Espalia::Application.log_error_messages?({ "LOG_ERROR_MESSAGES" => "true" })
    end

    should "turn messages off for any other value" do
      [ "false", "0", "", "TRUE", "yes", "off" ].each do |value|
        assert_not Espalia::Application.log_error_messages?({ "LOG_ERROR_MESSAGES" => value }), value.inspect
      end
    end

    should "set the switch from the process environment" do
      assert_equal Espalia::Application.log_error_messages?(ENV), Rails.configuration.x.log_error_messages
    end
  end
end
