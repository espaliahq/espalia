# frozen_string_literal: true

require "test_helper"

class Slack::ErrorsLogLabelTest < ActiveSupport::TestCase
  should "label an error by its class alone" do
    assert_equal "Slack::Errors::AuthenticationError", Slack::Errors::AuthenticationError.new("token for priya@example.com").log_label
  end

  should "add Slack's code when it is a snake_case word" do
    assert_equal "Slack::Errors::ApiError code=channel_not_found", Slack::Errors::ApiError.new(code: "channel_not_found").log_label
  end

  should "leave out a code that is anything else" do
    assert_equal "Slack::Errors::ApiError", Slack::Errors::ApiError.new(code: "user priya@example.com").log_label
  end
end
