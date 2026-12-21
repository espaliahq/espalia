# frozen_string_literal: true

require "test_helper"

class Slack::ErrorsLogLabelTest < ActiveSupport::TestCase
  context "while config.x.log_error_messages is off" do
    should "label an error by its class alone" do
      with_log_error_messages(false) do
        assert_equal "Slack::Errors::AuthenticationError", Slack::Errors::AuthenticationError.new("token for priya@example.com").log_label
      end
    end

    should "add Slack's code when it is a snake_case word" do
      with_log_error_messages(false) do
        assert_equal "Slack::Errors::ApiError code=channel_not_found", Slack::Errors::ApiError.new(code: "channel_not_found").log_label
      end
    end

    should "add Slack's code to an authentication error, for each code that raises one" do
      with_log_error_messages(false) do
        Slack::Client::AUTH_ERRORS.each do |code|
          assert_equal "Slack::Errors::AuthenticationError code=#{code}", Slack::Errors::AuthenticationError.new(code:).log_label
        end
      end
    end

    should "leave out a code that is anything else" do
      with_log_error_messages(false) do
        assert_equal "Slack::Errors::ApiError", Slack::Errors::ApiError.new(code: "user priya@example.com").log_label
      end
    end
  end

  context "while config.x.log_error_messages is on" do
    should "label an error by its class and message" do
      with_log_error_messages(true) do
        assert_equal "Slack::Errors::AuthenticationError: token revoked", Slack::Errors::AuthenticationError.new("token revoked").log_label
        assert_equal "Slack::Errors::ApiError: Slack API error: channel_not_found code=channel_not_found",
                     Slack::Errors::ApiError.new(code: "channel_not_found").log_label
      end
    end
  end
end
