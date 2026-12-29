# frozen_string_literal: true

ENV["RAILS_ENV"] ||= "test"
ENV["ORG_GRAPH_FORGETTING_KEY"] ||= "test-only-org-graph-forgetting-key"
require_relative "../config/environment"
require "rails/test_help"
require_relative "support/explorer_write_stream_assertions"
require_relative "support/out_of_scope_ratings"
require_relative "support/role_lens_fixture"
require_relative "support/org_graph_fixture"
require_relative "support/older_org_graph_streams"
require_relative "support/two_connection_race"
require_relative "support/feedback_exchange_producer_helpers"
require_relative "support/offline_hibob"
require_relative "support/hibob_hand_in"
require_relative "support/log_error_messages"
require_relative "support/pay_figure_assertions"
require_relative "support/account_membership_helpers"
require_relative "support/forgotten_membership_helpers"
require_relative "support/live_channel_helpers"
require_relative "support/live_tenant_channel_failures"
require_relative "support/mcp_request_credentials_helpers"
require_relative "support/planning_inputs_helpers"
require_relative "support/write_catalogue"
require_relative "support/paused_run"
require_relative "support/undated_seat"
require_relative "support/test_database_autovacuum"
require_relative "support/schema_step_back"
require_relative "support/with_routing_keeps_devise"
require_relative "support/test_shard"

paused_run = PausedRun.new
Minitest.after_run { paused_run.report }

TestDatabaseAutovacuum.turn_off

OmniAuth.config.test_mode = true
OmniAuth.config.logger = Rails.logger

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)
    parallelize_setup { TestDatabaseAutovacuum.turn_off }

    include FactoryBot::Syntax::Methods
    include PlanningInputsHelpers
    include HibobHandIn
    include LogErrorMessages

    setup { OrgGraph::StructureCache.clear }

    teardown do
      OmniAuth.config.mock_auth.clear
    end

    # Add more helper methods to be used by all tests here...
  end
end

Shoulda::Matchers.configure do |config|
  config.integrate do |with|
    with.test_framework :minitest
    with.library :rails
  end
end
