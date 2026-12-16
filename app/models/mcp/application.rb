# frozen_string_literal: true

# Doorkeeper OAuth application (== an MCP client registration) backed by
# our ApplicationRecord so the before_create UUID v7 callback applies.
# Doorkeeper's default model bypasses our AR base class — that's why we
# subclass here rather than using the gem default.
#
# Referenced from config/initializers/doorkeeper.rb via `application_class`.
class Mcp::Application < ApplicationRecord
  self.table_name = "oauth_applications"

  include ::Doorkeeper::Orm::ActiveRecord::Mixins::Application

  # Default inactivity window before a DCR-registered app is eligible
  # for pruning. The 8-hour token expiry means a real user re-authorises
  # the moment they need to act again, so 30 days is comfortably past
  # any reasonable abandonment of a CLI install.
  STALE_AFTER = 30.days

  scope :dynamically_registered, -> { where.not(dynamically_registered_at: nil) }

  # Apps registered via DCR whose last activity is older than `cutoff`.
  # Activity is the latest token issued, the latest approval asked for, or the
  # registration if neither exists. An approval still waiting counts until it
  # expires, so a client is never pruned while someone may yet approve its call.
  scope :dcr_stale, ->(cutoff: STALE_AFTER.ago) {
    dynamically_registered
      .joins(sanitize_sql_array([ <<~SQL, Mcp::PendingApproval.statuses[:pending] ]))
        LEFT JOIN (
          SELECT application_id, MAX(created_at) AS last_token_at
          FROM oauth_access_tokens
          GROUP BY application_id
        ) AS t ON t.application_id = oauth_applications.id
        LEFT JOIN (
          SELECT client_application_id,
                 MAX(CASE WHEN status = ? THEN expires_at ELSE created_at END) AS last_approval_at
          FROM mcp_pending_approvals
          GROUP BY client_application_id
        ) AS a ON a.client_application_id = oauth_applications.id
      SQL
      .where(
        "COALESCE(GREATEST(t.last_token_at, a.last_approval_at), oauth_applications.dynamically_registered_at) <= ?",
        cutoff
      )
  }
end
