# frozen_string_literal: true

# Error hierarchy for Slack Web API interactions.
#
# Used by {Slack::Client} and handled by the Slack notification delivery
# method (delivery is best-effort — failures are logged, not retried forever).
module Slack::Errors
  class Error < StandardError
    # @return [String, nil] the Slack error code (e.g. "channel_not_found")
    attr_reader :code

    # @return [String] the class and, when it is one of Slack's snake_case codes, the code
    def log_label
      label = ErrorReportLog.describe(self)
      code.to_s.match?(/\A[a-z_]+\z/) ? "#{label} code=#{code}" : label
    end
  end

  # Raised when the workspace token is missing/invalid/revoked
  # (Slack `invalid_auth`, `account_inactive`, `token_revoked`, `not_authed`, `no_permission`).
  class AuthenticationError < Error
    # @param message [String, nil]
    # @param code [String, nil]
    def initialize(message = nil, code: nil)
      @code = code
      super(message || "Slack authentication error: #{code}")
    end
  end

  # Raised on any other `ok: false` Slack response or transport failure.
  class ApiError < Error
    # @param code [String, nil]
    def initialize(code: nil)
      @code = code
      super("Slack API error: #{code}")
    end
  end
end
