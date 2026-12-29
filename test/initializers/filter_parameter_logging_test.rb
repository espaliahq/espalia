# frozen_string_literal: true

require "test_helper"

class FilterParameterLoggingTest < ActiveSupport::TestCase
  def filtered(params) = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters).filter(params)

  should "keep pay band figures out of the log, from the form and from a tool call" do
    assert_equal({ "pay_band" => "[FILTERED]" }, filtered("pay_band" => { "minimum" => "100000" }))
    assert_equal({ "arguments" => { "midpoint" => "[FILTERED]" } }, filtered("arguments" => { "midpoint" => "120000" }))
  end

  should "keep exchange rates out of the log, from the form and from a tool call" do
    assert_equal({ "exchange_rate" => "[FILTERED]" }, filtered("exchange_rate" => { "rate" => "0.5" }))
    assert_equal({ "arguments" => { "rate" => "[FILTERED]" } }, filtered("arguments" => { "rate" => "0.5" }))
    assert_equal({ "exchange_rate_id" => "id", "frequency" => "often" }, filtered("exchange_rate_id" => "id", "frequency" => "often"))
  end

  should "keep budget line amounts and head counts out of the log, from the form and from a tool call" do
    assert_equal({ "budget_line" => "[FILTERED]" }, filtered("budget_line" => { "amount" => "120000" }))
    assert_equal({ "arguments" => { "amount" => "[FILTERED]", "head_count" => "[FILTERED]" } },
                 filtered("arguments" => { "amount" => "120000", "head_count" => "2" }))
    assert_equal({ "budget_line_id" => "id" }, filtered("budget_line_id" => "id"))
  end

  should "keep actual pay out of the log, from a form and from a tool call" do
    assert_equal({ "pay" => "[FILTERED]" }, filtered("pay" => { "amount" => "92000", "basis" => "actual" }))
    assert_equal({ "arguments" => { "amount" => "[FILTERED]", "currency" => "AUD" } }, filtered("arguments" => { "amount" => "92000", "currency" => "AUD" }))
  end

  should "keep names and free text out of the log, from a form and from a tool call" do
    written = { "name" => "Ada Quill", "confirm_name" => "Ada Quill", "title" => "Staff Engineer", "role" => "Staff Engineer", "level" => "Staff Engineer",
                "description" => "x", "body" => "x", "text" => "x", "content" => "x", "comment" => "x", "note" => "x",
                "message" => "x", "reason" => "x", "rationale" => "x", "q" => "Ada", "query" => "Ada", "payload" => "{}", "cost_centre" => "x" }
    assert_equal written.transform_values { "[FILTERED]" }, filtered(written)
    camel = { "displayName" => "Ada Quill", "fullName" => "Ada Quill", "Name" => "Ada Quill", "surname" => "Quill" }
    assert_equal camel.transform_values { "[FILTERED]" }, filtered(camel)
    assert_equal({ "arguments" => { "body" => "[FILTERED]", "custom_type_label" => "[FILTERED]" } },
                 filtered("arguments" => { "body" => "x", "custom_type_label" => "x" }))
  end

  should "leave ids and keys that only start with a filtered word readable" do
    assert_equal({ "role_id" => "id", "name_order" => "last_first", "titles_count" => 2, "body_id" => "id", "nameOrder" => "x" },
                 filtered("role_id" => "id", "name_order" => "last_first", "titles_count" => 2, "body_id" => "id", "nameOrder" => "x"))
  end

  should "keep a list cursor out of the log, by exact key" do
    assert_equal({ "cursor" => "[FILTERED]", "cursor_kind" => "x" }, filtered("cursor" => "abc", "cursor_kind" => "x"))
  end

  should "keep a feedback draft's token out of the log, in the params and in the request line's address" do
    assert_equal({ "draft" => "[FILTERED]", "form" => { "draft" => "[FILTERED]" }, "draft_status" => "open" },
                 filtered("draft" => "tok", "form" => { "draft" => "tok" }, "draft_status" => "open"))
    # The address is covered for a top-level draft only: ?form[draft]= reaches the query string as "form[draft]".
    request = ActionDispatch::Request.new(Rack::MockRequest.env_for("/evidence?draft=tok&give=1").merge(Rails.application.env_config))
    assert_equal "/evidence?draft=[FILTERED]&give=1", request.filtered_path
  end

  should "leave a band's id and other limits readable" do
    assert_equal({ "pay_band_id" => "id", "maximum_rows" => 3 }, filtered("pay_band_id" => "id", "maximum_rows" => 3))
  end
end
