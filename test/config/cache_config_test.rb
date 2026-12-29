# frozen_string_literal: true

require "test_helper"

class CacheConfigTest < ActiveSupport::TestCase
  test "production expires cache entries after 30 days and keeps the shared options" do
    production = Rails.application.config_for(:cache, env: "production")

    assert_equal "cache", production[:database]
    assert_equal 30.days.to_i, production[:store_options][:max_age]
    assert_equal 256.megabytes, production[:store_options][:max_size]
    assert_predicate production[:store_options][:namespace], :present?
  end
end
